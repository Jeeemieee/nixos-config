import json
import shlex
from typing import Annotated

home = f"/home/{user}"
project = f"{home}/sysprobe"
fixture = "/sys/devices/system/clockevents"


def asUser(command: Annotated[str, "A command run as the VM user outside the sandbox"]):
    # Close stdin so the command cannot consume the test driver's channel
    _environment_ = f"HOME={home} USER={user} XDG_RUNTIME_DIR=/run/user/1000 PATH=/run/wrappers/bin:/run/current-system/sw/bin"
    return f"sudo -u {user} env -i {_environment_} bash -c {shlex.quote(command)} < /dev/null"


def session(command: Annotated[str, "The shell command inside the session"], options: Annotated[str, "Worker options, or empty for an ordinary session"] = ""):
    # Both launchers use the real session view and broker
    return asUser(f"cd {project} && worker-shell {options} -c {shlex.quote(command)}")


machine.start()
machine.wait_for_unit("multi-user.target")
machine.wait_for_unit("user@1000.service")

with subtest("The blocks' pinned MPI has UCX, and the VM has two physical cores"):
    print("blocks pin:", blocksRevision, "MPI version:", mpiVersion, "program:", mpiProgram)
    print(machine.succeed(f"{mpiInfo} --version"))
    ucx = machine.succeed(f"{mpiInfo} --parsable --param pml ucx")
    print("UCX component:", ucx)
    assert ("mca:pml:ucx:" in ucx), ucx
    # QEMU's two CPUs have one thread each; verify the independent kernel topology before asking hwloc
    topology = json.loads(machine.succeed("lscpu --json --extended=CPU,CORE,SOCKET"))["cpus"]
    assert (len({(cpu["socket"], cpu["core"]) for cpu in topology}) == 2), topology
    assert (machine.succeed(asUser(f"{hwlocCalc} --whole-system --number-of core all 2>/tmp/hwloc-host.err")) == "2\n")
    assert (machine.succeed("cat /tmp/hwloc-host.err") == "")

# A root-owned sysfs attribute alone cannot distinguish a read-only mount from normal permissions
# This disposable VM fixture is writable by the same user, with a separately mounted child
machine.succeed(
    f"mount -t tmpfs -o mode=0777 tmpfs {fixture}",
    f"mkdir {fixture}/nested && mount -t tmpfs -o mode=0777 tmpfs {fixture}/nested",
    asUser(f"printf control > {fixture}/attribute; printf nested > {fixture}/nested/attribute"),
)
readonlyProbe = r'''
import errno
import os
from pathlib import Path

fixture = Path("/sys/devices/system/clockevents")
# Check effective flags on synthetic directories as well as every visible sysfs submount
paths = {Path("/sys"), Path("/sys/class/net"), Path("/sys/devices/system"), fixture, fixture / "nested"}
for line in Path("/proc/self/mountinfo").read_text().splitlines():
    mount = line.split()[4]
    if ((mount == "/sys") or mount.startswith("/sys/")):
        paths.add(Path(mount))
for path in sorted(paths):
    assert (os.statvfs(path).f_flag & os.ST_RDONLY), f"writable mount: {path}"
# Real network links, when exposed, must resolve inside the read-only view
for entry in Path("/sys/class/net").iterdir():
    target = entry.resolve(strict=True)
    assert target.is_relative_to("/sys/devices"), target
    assert (os.statvfs(target).f_flag & os.ST_RDONLY), target
# Existing files, creation and deletion all fail with EROFS, not just an ownership denial
for directory in (fixture, fixture / "nested"):
    for operation in ("open", "create", "unlink"):
        path = directory / ("new" if (operation == "create") else "attribute")
        try:
            if (operation == "unlink"):
                path.unlink()
            else:
                descriptor = os.open(path, os.O_WRONLY | (os.O_CREAT if (operation == "create") else 0), 0o600)
                os.close(descriptor)
        except OSError as error:
            assert (error.errno == errno.EROFS), (operation, path, error)
        else:
            raise AssertionError(f"{operation} succeeded under /sys: {path}")
'''
with subtest("The read-only check rejects writable sysfs"):
    control = machine.fail(asUser(f"python3 -c {shlex.quote(readonlyProbe)}") + " 2>&1")
    assert ("writable mount:" in control), control

# The same probe runs as an ordinary job and from the project's committed acceptance tests
# Subprocess streams are captured separately, never filtered, and logged before judging them
probe = f'''import json
import os
import subprocess
import sys

assert (sys.argv[1:] == ["sys"]), "expected the single test selector: sys"
assert not any(name.startswith(("OMPI_MCA_", "UCX_", "HWLOC_")) for name in os.environ), "no MPI or hwloc workarounds"
mpi = subprocess.run([{mpiProgram!r}], capture_output=True, text=True)
topology = subprocess.run([{hwlocCalc!r}, "--whole-system", "--number-of", "core", "all"], capture_output=True, text=True)
print(json.dumps({{"mpi": [mpi.returncode, mpi.stdout, mpi.stderr], "topology": [topology.returncode, topology.stdout, topology.stderr]}}), flush=True)
assert (mpi.returncode == 0), mpi.stderr
assert (mpi.stdout == "mpi-sys-ok\\n"), repr(mpi.stdout)
assert (topology.returncode == 0), topology.stderr
assert (topology.stdout == "2\\n"), repr(topology.stdout)
assert (topology.stderr == ""), topology.stderr
''' + readonlyProbe
machine.succeed(asUser("git init -q -b main ~/sysprobe && mkdir ~/sysprobe/tests"))
files = {
    "tests/probe.py": probe,
    "workers.toml": '[tests]\npaths = ["tests"]\nall = ["python3", "tests/probe.py", "sys"]\nselected = ["python3", "tests/probe.py"]\n',
}
for path, content in files.items():
    machine.succeed(asUser(f"printf %s {shlex.quote(content)} > {project}/{path}"))
# Commits are confined to this VM's disposable test repository
machine.succeed(asUser("cd ~/sysprobe && git add . && git -c user.name=t -c user.email=t@t commit -qm base && git branch b1"))

with subtest("An ordinary session stays without sysfs; its queued job sees read-only topology"):
    status, _ = machine.execute(
        session("test ! -e /sys && queue run -- python3 tests/probe.py sys; result=$?; test ! -e /sys || exit 99; exit $result")
        + " > /tmp/ordinary.out 2> /tmp/ordinary.err"
    )
    output = machine.succeed("cat /tmp/ordinary.out")
    errors = machine.succeed("cat /tmp/ordinary.err")
    print("ordinary stdout:", output, "ordinary stderr:", errors)
    assert (status == 0), (status, output, errors)

# Use an implementer's approved test list, not a manager's command or an injected request environment
machine.succeed(
    asUser("mkdir -p ~/workers/sysprobe/instructions/b1"),
    asUser("printf 'branch: b1\nname: mpi\nrole: implementer\n\nCheck sysfs.\n' > ~/workers/sysprobe/instructions/b1/mpi.md"),
    session("test ! -e /sys", "--branch b1 --name mpi"),
)
intent = """# Intent
## Goal
Check the MPI environment.
## Changes
- `tests/probe.py`
## Not changed
Session isolation.
## Acceptance criteria
- MPI prints only its sentinel and sysfs is read-only
## Tests
- `sys`: MPI, topology and write refusal
## Approach 1: Probe the job
### Trade-offs
Exercises the real environment.
### Steps
- Run the probe
## Approach 2: Inspect arguments
### Trade-offs
Cheaper but cannot prove kernel enforcement.
### Steps
- Inspect the mount arguments
## Recommendation
Approach 1 for observable behaviour.
## Open questions
None.
"""
machine.succeed(asUser(f"printf %s {shlex.quote(intent)} > ~/workers/sysprobe/b1/mpi/reports/intent.md"))
machine.succeed(asUser("printf '1\n\nyes\n' | workers approve sysprobe/b1/mpi"))
with subtest("Acceptance uses the same job view without a worker-supplied environment"):
    status, _ = machine.execute(
        session("test ! -e /sys && queue acceptance; result=$?; test ! -e /sys || exit 99; exit $result", "--branch b1 --name mpi")
        + " > /tmp/acceptance.out 2> /tmp/acceptance.err"
    )
    output = machine.succeed("cat /tmp/acceptance.out")
    errors = machine.succeed("cat /tmp/acceptance.err")
    print("acceptance stdout:", output, "acceptance stderr:", errors)
    assert (status == 0), (status, output, errors)
    records = [json.loads(line) for line in machine.succeed(f"cat {home}/workers/sysprobe/b1/mpi/records/runs.jsonl").splitlines()]
    assert ((records[-1]["mode"], records[-1]["list"], records[-1]["tests"], records[-1]["exit"]) == ("acceptance", "approved", ["sys"], 0)), records[-1]

# Parallel, timing and exclusive change scheduling/resources, not Broker._job's sandbox construction
# Confirm neither the ordinary job nor acceptance changed the outside writable controls
machine.succeed(asUser(f"test $(cat {fixture}/attribute) = control && test $(cat {fixture}/nested/attribute) = nested"))
