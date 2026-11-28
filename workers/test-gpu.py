import base64
import json
import shlex
import time

home = f"/home/{user}"
folders = f"{home}/workers"
areas = f"{home}/scratch/workers"
cdiPath = "/run/cdi/nvidia-container-toolkit.json"
controlNode = "/dev/nvidia-worker-control"
deviceNode = "/dev/nvidia-worker-gpu"


def asUser(command):
    """Run a command as the user, outside every sandbox"""
    environment = f"HOME={home} USER={user} XDG_RUNTIME_DIR=/run/user/1000 PATH=/run/wrappers/bin:/run/current-system/sw/bin"
    return f"sudo -u {user} env -i {environment} bash -c {shlex.quote(command)} < /dev/null"


def approved(project, name):
    """Open an implementer's copy without a form; the roles check owns approval semantics"""
    record = f"~/.local/state/workers/{project}/approvals/b1/{name}"
    return f"[ -e {record} ] || printf '\nyes\n' | workers approve --without-form {project}/b1/{name} > /dev/null 2>&1; "


def worker(name, script, project="alpha"):
    """Run a script in one implementer's sandbox"""
    return asUser(approved(project, name) + f"cd ~/{project} && worker-shell --branch b1 --name {name} -c {shlex.quote(script)}")


def background(command, log):
    machine.succeed(f"({command}) > {log} 2>&1 &")


def boot():
    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("user@1000.service")


def until(condition, timeout=20, required=True):
    """Wait for an independently observable condition"""
    deadline = time.time() + timeout * pace
    while not condition():
        if (time.time() > deadline):
            assert not required, "the condition did not come about in time"
            return
        time.sleep(0.3)


def lockState(name):
    return machine.succeed(f"if flock -n /run/worker-queue/{name} true; then echo free; else echo taken; fi").strip()


def waiting():
    return json.loads(machine.succeed(asUser("workers status --json")))["machine"]["queue"]["waiting"]


def status(name="status", project="gamma"):
    return machine.succeed(worker(name, "queue status", project))


def openGate(name, workerName="a", project="alpha"):
    machine.succeed(f"touch {areas}/{project}/b1/{workerName}/{name}")


def fixture():
    """Install a root-owned stand-in CDI document, two character devices and the documented driver files"""
    cdi = {
        "cdiVersion": "0.5.0",
        "kind": "nvidia.com/gpu",
        "devices": [
            {
                "name": "all",
                "containerEdits": {
                    "deviceNodes": [{"path": deviceNode}],
                    "hooks": [],
                    "mounts": [],
                },
            }
        ],
        "containerEdits": {
            "deviceNodes": [{"path": controlNode}],
            "hooks": [],
            "mounts": [],
        },
    }
    encoded = base64.b64encode(json.dumps(cdi).encode()).decode()
    machine.succeed(
        "mkdir -p /run/cdi /run/opengl-driver/lib"
        f" && printf %s {shlex.quote(encoded)} | base64 -d > {cdiPath}"
        " && printf driver > /run/opengl-driver/lib/libcuda.so.1"
        " && printf management > /run/opengl-driver/lib/libnvidia-ml.so.1"
        f" && rm -f {controlNode} {deviceNode}"
        f" && mknod {controlNode} c 1 3 && mknod {deviceNode} c 1 5"
        f" && chmod 0444 {cdiPath} /run/opengl-driver/lib/libcuda.so.1 /run/opengl-driver/lib/libnvidia-ml.so.1"
        f" && chmod 0666 {controlNode} {deviceNode}"
    )


machine.start(allow_reboot=True)
boot()
emulated = machine.succeed("systemd-detect-virt").strip() != "kvm"
pace = 10 if emulated else 1
print("emulated:", emulated, "pace:", pace)
machine.succeed(
    asUser(
        "mkdir -p ~/alpha ~/beta ~/gamma"
        " && for p in alpha beta gamma; do git -C ~/$p init -q -b main"
        " && git -C ~/$p -c user.name=t -c user.email=t@t commit -q --allow-empty -m base"
        " && git -C ~/$p branch b1; done"
    )
)
fixture()

with subtest("GPU1: only a --gpu job receives the CDI devices, while the existing driver path stays read-only"):
    script = (
        f"test -e /run/opengl-driver/lib/libcuda.so.1 && test ! -e {controlNode} && test ! -e {deviceNode}"
        f" && queue run -- bash -c 'test ! -e {controlNode} && test ! -e {deviceNode} && echo ordinary-hidden'"
        " && queue run --gpu --memory 128M -- bash -c '"
        f"test -c {controlNode} && test -c {deviceNode}"
        " && test -r /run/opengl-driver/lib/libcuda.so.1"
        " && test -r /run/opengl-driver/lib/libnvidia-ml.so.1"
        " && ! echo changed >> /run/opengl-driver/lib/libcuda.so.1"
        " && echo gpu-visible'"
        " && queue run --parallel --gpu -- true"
    )
    out = machine.succeed(worker("view", script))
    assert "ordinary-hidden" in out and "gpu-visible" in out, out

with subtest("GPU2: one token serialises GPU jobs, and a waiter holds no slot, parallel token or memory"):
    first = "touch $WORKER_SCRATCH/gpu2-first; until [ -e $WORKER_SCRATCH/gpu2-release ]; do sleep 0.2; done"
    second = "touch $WORKER_SCRATCH/gpu2-second; until [ -e $WORKER_SCRATCH/gpu2-second-release ]; do sleep 0.2; done"
    background(worker("a", f"queue run --gpu --memory 128M -- bash -c {shlex.quote(first)}"), "/tmp/gpu2-a")
    until(lambda: machine.execute(f"test -e {areas}/alpha/b1/a/gpu2-first")[0] == 0)
    held = status()
    assert "gpu: held by job alpha/b1/a" in held, held
    background(worker("b", f"queue run --parallel --gpu --memory 128M -- bash -c {shlex.quote(second)}", "beta"), "/tmp/gpu2-b")
    until(lambda: waiting() >= 1)
    assert machine.execute(f"test -e {areas}/beta/b1/b/gpu2-second")[0] != 0
    assert lockState("parallel1") == "free"
    assert [lockState("slot1"), lockState("slot2")].count("taken") == 1
    assert "job memory: 128 MiB reserved" in status("status2")
    assert "ordinary-ran" in machine.succeed(worker("ordinary", "queue run -- echo ordinary-ran", "gamma"))
    openGate("gpu2-release")
    until(lambda: machine.execute(f"test -e {areas}/beta/b1/b/gpu2-second")[0] == 0)
    assert "gpu: held by job beta/b1/b" in status("status3"), status("status3")
    openGate("gpu2-second-release", "b", "beta")
    until(lambda: lockState("gpu") == "free")

with subtest("GPU3: the user's resource-shaped hold waits, blocks new GPU jobs only, and releases explicitly"):
    out = machine.succeed(asUser("queue hold --gpu; queue hold --gpu"))
    assert "already held" in out, out
    held = status("status4")
    assert "gpu: held by user" in held, held
    units = machine.succeed(asUser("systemctl --user list-units --plain --no-legend --all 'worker-queue-hold-*' | awk '{ print $1 }'"))
    assert units.split() == ["worker-queue-hold-gpu.service"], units
    inside = machine.fail(worker("inside-hold", "queue hold --gpu 2>&1"))
    assert "outside every worker sandbox" in inside, inside
    waitingJob = "touch $WORKER_SCRATCH/gpu3-start; until [ -e $WORKER_SCRATCH/gpu3-release ]; do sleep 0.2; done"
    background(worker("held", f"queue run --parallel --gpu --memory 128M -- bash -c {shlex.quote(waitingJob)}", "beta"), "/tmp/gpu3-held")
    until(lambda: waiting() >= 1)
    assert lockState("parallel1") == "free" and lockState("slot1") == "free" and lockState("slot2") == "free"
    assert "job memory: 0 MiB reserved" in status("status5")
    assert "ordinary-during-hold" in machine.succeed(worker("during-hold", "queue run -- echo ordinary-during-hold", "gamma"))
    machine.succeed(asUser("queue release --gpu"))
    until(lambda: machine.execute(f"test -e {areas}/beta/b1/held/gpu3-start")[0] == 0)
    openGate("gpu3-release", "held", "beta")
    until(lambda: lockState("gpu") == "free")
    released = machine.fail(asUser("queue release --gpu 2>&1"))
    assert "no GPU hold" in released, released

    runningJob = "touch $WORKER_SCRATCH/gpu3-running; until [ -e $WORKER_SCRATCH/gpu3-running-release ]; do sleep 0.2; done"
    background(worker("running", f"queue run --gpu -- bash -c {shlex.quote(runningJob)}"), "/tmp/gpu3-running")
    until(lambda: machine.execute(f"test -e {areas}/alpha/b1/running/gpu3-running")[0] == 0)
    background(asUser("queue hold --gpu && touch /tmp/gpu3-hold-effective"), "/tmp/gpu3-holder")
    time.sleep(1 * pace)
    assert machine.execute("test -e /tmp/gpu3-hold-effective")[0] != 0
    openGate("gpu3-running-release", "running")
    until(lambda: machine.execute("test -e /tmp/gpu3-hold-effective")[0] == 0)
    assert "gpu: held by user" in status("status6")
    assert json.loads(machine.succeed(f"tail -n 1 {folders}/alpha/b1/running/records/runs.jsonl"))["exit"] == 0
    machine.succeed(asUser("queue release --gpu"))

with subtest("GPU4: acceptance accepts --gpu and waits for the token before its independent approval refusal"):
    machine.succeed(asUser("queue hold --gpu"))
    background(worker("accept", "queue acceptance --gpu; echo $? > $WORKER_SCRATCH/gpu4-result"), "/tmp/gpu4-accept")
    until(lambda: waiting() >= 1)
    assert machine.execute(f"test -e {areas}/alpha/b1/accept/gpu4-result")[0] != 0
    machine.succeed(asUser("queue release --gpu"))
    until(lambda: machine.execute(f"test -e {areas}/alpha/b1/accept/gpu4-result")[0] == 0)
    assert machine.succeed(f"cat {areas}/alpha/b1/accept/gpu4-result").strip() == "2"
    acceptanceLog = machine.succeed("cat /tmp/gpu4-accept")
    assert "usage:" not in acceptanceLog and "approved without tests" in acceptanceLog, acceptanceLog
    acceptanceAll = machine.fail(worker("accept-all", "queue acceptance --all --gpu 2>&1"))
    assert "usage:" not in acceptanceAll and "manager" in acceptanceAll, acceptanceAll

with subtest("GPU5: unsupported requests and incomplete CDI/runtime data refuse without a fallback or leaked token"):
    unsupported = machine.fail(worker("unsupported", "queue timing --gpu -- true 2>&1"))
    assert "--gpu" in unsupported and "nothing was run" in unsupported, unsupported
    forgedScript = r'''
import json, os, socket, struct
path = os.environ["WORKER_QUEUE_SOCKET"]
requests = [
    {"mode": "run", "command": ["true"], "folder": os.getcwd(), "environment": {}, "gpu": "yes"},
    {"mode": "timing", "command": ["true"], "folder": os.getcwd(), "environment": {}, "gpu": True},
    {"mode": "run", "command": ["true"], "folder": os.getcwd(), "environment": {}, "gpu": True, "extra": True},
]
for request in requests:
    body = json.dumps(request).encode()
    connection = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    connection.connect(path)
    socket.send_fds(connection, [struct.pack(">I", len(body)) + body], [0, 1, 2])
    print(connection.recv(65536).decode(), end="")
'''
    encoded = base64.b64encode(forgedScript.encode()).decode()
    forged = machine.succeed(worker("forged", f"echo {encoded} | base64 -d | python3"))
    assert "Boolean" in forged and "cannot ask for the GPU" in forged and "exactly the fields" in forged, forged

    machine.succeed(f"mv {cdiPath} {cdiPath}.away")
    missing = machine.fail(worker("missing-cdi", "queue run --gpu -- echo should-not-run 2>&1"))
    assert "CDI" in missing and "should-not-run" not in missing, missing
    assert lockState("gpu") == "free"
    machine.succeed(f"mv {cdiPath}.away {cdiPath}")

    machine.succeed(f"cp {cdiPath} {cdiPath}.good && printf '{{' > {cdiPath}")
    malformed = machine.fail(worker("malformed-cdi", "queue run --gpu -- true 2>&1"))
    assert "CDI" in malformed and "JSON" in malformed, malformed
    assert lockState("gpu") == "free"
    machine.succeed(f"mv {cdiPath}.good {cdiPath}")

    machine.succeed("mv /run/opengl-driver/lib/libcuda.so.1 /run/opengl-driver/lib/libcuda.so.1.away")
    library = machine.fail(worker("missing-library", "queue run --gpu -- true 2>&1"))
    assert "libcuda.so.1" in library, library
    assert lockState("gpu") == "free"
    machine.succeed("mv /run/opengl-driver/lib/libcuda.so.1.away /run/opengl-driver/lib/libcuda.so.1")

    machine.succeed(f"rm {deviceNode}")
    node = machine.fail(worker("missing-node", "queue run --gpu -- true 2>&1"))
    assert deviceNode in node, node
    assert lockState("gpu") == "free"
    machine.succeed(f"mknod {deviceNode} c 1 5 && chmod 0666 {deviceNode}")

with subtest("GPU6: client loss, failure and reboot release the token and the transient user hold"):
    assert machine.execute(worker("failed", "queue run --gpu -- false"))[0] != 0
    until(lambda: lockState("gpu") == "free")
    killed = (
        "queue run --gpu -- sleep 300 & client=$!; "
        "until queue status | grep -q 'gpu: held by job'; do sleep 0.2; done; "
        "kill -KILL $client; wait $client || true; "
        "until queue status | grep -q 'gpu: free'; do sleep 0.2; done"
    )
    machine.succeed(worker("killed", killed))
    assert lockState("gpu") == "free"
    machine.succeed(asUser("queue hold --gpu"))
    assert lockState("gpu") == "taken"
    machine.reboot()
    boot()
    assert lockState("gpu") == "free"
    assert "gpu: free" in status("after-reboot")
    units = machine.succeed(asUser("systemctl --user list-units --plain --no-legend --all 'worker-queue-hold-*' | awk '{ print $1 }'"))
    assert units.strip() == "", units
