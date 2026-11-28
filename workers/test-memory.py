import contextlib
import json
import shlex
import time

# The memory lane of the queue (docs/WORKERS.md, "The queue"). The machine's settings, from the check in modules/dev/workers.nix:
# totalMemory 1G and agentsMemory 512M, so the jobs' budget is 512 MiB, in units of 32 MiB; a run job reserves 64 MiB unless it
# says more, run --parallel 128 MiB, timing 64 MiB; memoryWaitSeconds and exclusiveWaitSeconds are both 15
home = f"/home/{user}"
folders = f"{home}/workers"
areas = f"{home}/scratch/workers"
budget = 512 << 20
memoryWait = 15
exclusiveWait = 15
# The paragraph that every role's text gets about the queue's modes
roleParagraph = "Never use `queue exclusive` to get memory"


def asUser(command):
    """Run a command as the user, outside any sandbox"""
    environment = f"HOME={home} USER={user} XDG_RUNTIME_DIR=/run/user/1000 PATH=/run/wrappers/bin:/run/current-system/sw/bin"
    # Its input is closed off: sudo forwards its input to the command, and here that input is the channel of the test driver's own commands
    return f"sudo -u {user} env -i {environment} bash -c {shlex.quote(command)} < /dev/null"


def worker(name, script, project="alpha"):
    """Run a script in the sandbox of an implementer of branch b1, approved once without a form (the lock's tests are in workers-roles)"""
    record = f"~/.local/state/workers/{project}/approvals/b1/{name}"
    approve = f"[ -e {record} ] || printf '\\nyes\\n' | workers approve --without-form {project}/b1/{name} > /dev/null 2>&1; "
    return asUser(approve + f"cd ~/{project} && worker-shell --branch b1 --name {name} -c {shlex.quote(script)}")


def background(command, log):
    machine.succeed(f"({command}) > {log} 2>&1 &")


def taken(name):
    """Whether a lock file of the queue is held now"""
    return machine.execute(f"flock -n /run/worker-queue/{name} true")[0] != 0


def records(name, project="alpha"):
    """Every line of a worker's run records, start and end lines alike"""
    return [json.loads(line) for line in machine.succeed(f"cat {folders}/{project}/b1/{name}/records/runs.jsonl 2>/dev/null; true").splitlines()]


def scratch(name, project="alpha"):
    return f"{areas}/{project}/b1/{name}"


def stamp(name, file, project="alpha"):
    """A time that a sandbox or a job wrote with date +%s.%N"""
    return float(machine.succeed(f"cat {scratch(name, project)}/{file}"))


def gate(name):
    """Inside a sandbox or a job: wait here until the test lets it go on, with openGate()"""
    return f'until [ -e "$WORKER_SCRATCH/{name}" ]; do sleep 0.2; done'


def openGate(name, of, project="alpha"):
    machine.succeed(f"mkdir -p {scratch(of, project)} && touch {scratch(of, project)}/{name}")


def sandboxEnded(name, project="alpha", timeout=30):
    machine.wait_until_succeeds(asUser(f"! systemctl --user is-active --quiet worker:{project}:b1:{name}.scope"), timeout=timeout * pace)


def jobUnits(name, project="alpha"):
    return machine.succeed(asUser(f"systemctl --user list-units --plain --no-legend 'job-worker:{project}:b1:{name}-*.scope' | awk '{{ print $1 }}'")).split()


failures = []


@contextlib.contextmanager
def case(name):
    """A subtest whose failure is written down and does not end the run: the check fails at its end with every failed case.
    It yields a list of steps that end what it left running, which are taken however it ends, so that the next case starts clean"""
    afterwards = []
    with subtest(name):
        try:
            yield afterwards
        except Exception as error:
            print(f"FAILED: {name}: {error!r}")
            failures.append(f"{name}: {error!r}")
        finally:
            for step in afterwards:
                step()


machine.start()
machine.wait_for_unit("multi-user.target")
machine.wait_for_unit("user@1000.service")
# On a host without hardware virtualisation this machine is emulated and many times slower: what has to last lasts longer there
pace = 1 if (machine.succeed("systemd-detect-virt").strip() == "kvm") else 10
print("pace:", pace)
machine.succeed(
    asUser(
        "mkdir -p ~/alpha ~/beta"
        " && for p in alpha beta; do git -C ~/$p init -q -b main && git -C ~/$p -c user.name=t -c user.email=t@t commit -q --allow-empty -m base && git -C ~/$p branch b1; done"
    )
)
allocate = "python3 -c \"import time; x = b'x' * (%d << 20); time.sleep(%d); print('he' + 'ld')\""

with case("M1: a request larger than the budget, a size that is none, and exclusive with a size are refused at once; nothing runs"):
    script = (
        'queue run --memory 1G -- echo should-not-run; echo "big=$?";'
        ' for value in 0 -1 abc 1.5G 64X; do queue run --memory "$value" -- echo should-not-run; echo "value=$value exit=$?"; done;'
        ' queue run --memory; echo "missing=$?";'
        ' queue exclusive --memory 64M -- echo should-not-run; echo "exclusive=$?";'
        ' queue run --memory 64M -- echo control-ran; echo "control=$?"'
    )
    out = machine.succeed(worker("m1", script) + " 2>&1")
    print("M1:", out)
    assert "big=2" in out and "512 MiB" in out and "jobsMemory" in out, out
    for value in ("0", "-1", "abc", "1.5G", "64X"):
        assert f"value={value} exit=2" in out, (value, out)
    assert "missing=2" in out and "exclusive=2" in out and "should-not-run" not in out, out
    # Control: a size within the budget runs, and it is the only run this worker has a record of
    assert "control-ran" in out and "control=0" in out, out
    assert [entry["command"] for entry in records("m1")] == [["echo", "control-ran"]] * 2, records("m1")

with case("M2: a job's own memory limit is its reservation: the default of its mode, or its size rounded up to whole units"):
    expected = [("m2a", "queue run --", 64), ("m2b", "queue run --parallel --", 128), ("m2c", "queue timing --", 64), ("m2d", "queue run --memory 100M --", 128)]
    found = {}
    for name, command, mebibytes in expected:
        background(worker(name, f"{command} bash -c {shlex.quote(gate('m2-read'))}"), f"/tmp/{name}")
        machine.wait_until_succeeds(asUser(f"systemctl --user list-units --plain --no-legend 'job-worker:alpha:b1:{name}-*.scope' | grep -q ."), timeout=30 * pace)
        limit = machine.succeed(asUser(f"systemctl --user show -p MemoryMax --value {jobUnits(name)[0]}")).strip()
        openGate("m2-read", name)
        sandboxEnded(name)
        found[name] = (limit, records(name)[-1].get("memory_reserved"))
        print("M2", name, command, found[name])
    for name, command, mebibytes in expected:
        assert found[name] == (str(mebibytes << 20), mebibytes << 20), found

with case("M3: two jobs whose reservations fit run together; a third waits until one ends; the status shows who holds how much") as afterwards:
    afterwards.append(lambda: openGate("m3-status", "m3a"))
    job = f"date +%s.%N > $WORKER_SCRATCH/start; sleep {4 * pace}; date +%s.%N > $WORKER_SCRATCH/end"
    background(worker("m3a", f"queue run --memory 256M -- bash -c {shlex.quote(job)} & {gate('m3-status')}; queue status; wait"), "/tmp/m3a")
    background(worker("m3b", f"queue run --memory 256M -- bash -c {shlex.quote(job)}", "beta"), "/tmp/m3b")
    machine.wait_until_succeeds(f"test -e {scratch('m3a')}/start && test -e {scratch('m3b', 'beta')}/start", timeout=30 * pace)
    background(worker("m3c", f"queue run --memory 256M -- bash -c {shlex.quote(job)}"), "/tmp/m3c")
    openGate("m3-status", "m3a")
    machine.wait_until_succeeds(f"test -e {scratch('m3c')}/end", timeout=40 * pace)
    sandboxEnded("m3a")
    spans = {name: [stamp(name, point, project) for point in ("start", "end")] for name, project in (("m3a", "alpha"), ("m3b", "beta"), ("m3c", "alpha"))}
    status = machine.succeed("cat /tmp/m3a")
    print("M3:", spans, status)
    assert spans["m3a"][0] < spans["m3b"][1] and spans["m3b"][0] < spans["m3a"][1], spans
    assert spans["m3c"][0] >= min(spans["m3a"][1], spans["m3b"][1]) - 0.5, spans
    assert records("m3c")[-1]["waited_s"] >= 1 and records("m3c")[-1]["memory_reserved"] == 256 << 20, records("m3c")
    assert "job memory: 512 MiB reserved, 0 MiB free of 512 MiB" in status and "run, running, 256 MiB" in status, status
    assert status.strip().splitlines()[-1].startswith("this sandbox:"), status

with case("M4: a job beyond its reservation is stopped and told how to ask for more; a job beside it goes on"):
    background(worker("m4b", f"queue run --memory 128M -- {allocate % (50, 3 * pace)}; echo \"beside=$?\"", "beta"), "/tmp/m4b")
    out = machine.succeed(worker("m4a", f'queue run -- {allocate % (100, 0)}; echo "over=$?"; queue run --memory 160M -- {allocate % (100, 0)}; echo "asked=$?"') + " 2>&1")
    machine.wait_until_succeeds("grep -q beside= /tmp/m4b", timeout=30 * pace)
    beside = machine.succeed("cat /tmp/m4b")
    stopped = [entry for entry in records("m4a") if ("exit" in entry)][0]
    print("M4:", out, beside, stopped)
    assert "over=137" in out and "reservation of 64 MiB" in out and "--memory" in out, out
    # Control: the same allocation with a size runs, and nothing is said about memory
    assert "asked=0" in out and out.count("held") == 1 and out.count("reservation of") == 1, out
    assert "beside=0" in beside and "held" in beside, beside
    assert stopped["exit"] == 137 and stopped["memory_stops"] >= 1 and stopped["memory_reserved"] == 64 << 20, stopped

with case("M5: a big job behind a stream of small ones starts once it has waited memoryWaitSeconds, and no new small job passes it then") as afterwards:
    afterwards += [lambda: openGate("stop", "feed1"), lambda: openGate("stop", "feed2", "beta")]
    # Each small job writes when it starts and ends: between two of a feeder's jobs there is a short gap, and when both
    # feeders' gaps meet, all memory is truly free and the big job may rightly take it before the gate
    feeder = f"while [ ! -e $WORKER_SCRATCH/stop ]; do queue run --memory 256M -- bash -c 'date +%s.%N >> $WORKER_SCRATCH/starts; sleep {3 * pace}; date +%s.%N >> $WORKER_SCRATCH/ends'; done"
    background(worker("feed1", feeder), "/tmp/feed1")
    machine.wait_until_succeeds(f"test -e {scratch('feed1')}/starts", timeout=30 * pace)
    time.sleep(1.5 * pace)
    background(worker("feed2", feeder, "beta"), "/tmp/feed2")
    machine.wait_until_succeeds(f"test -e {scratch('feed2', 'beta')}/starts", timeout=30 * pace)
    big = "date +%s.%N > $WORKER_SCRATCH/queued; queue run --memory 512M -- bash -c 'date +%s.%N > $WORKER_SCRATCH/started; sleep 1'; echo \"big=$?\""
    background(worker("m5big", big), "/tmp/m5big")
    machine.wait_until_succeeds("grep -q big= /tmp/m5big", timeout=(memoryWait + 20 * pace) * 2)
    openGate("stop", "feed1")
    openGate("stop", "feed2", "beta")
    sandboxEnded("feed1", timeout=20)
    sandboxEnded("feed2", "beta", timeout=20)
    queued, started = stamp("m5big", "queued"), stamp("m5big", "started")
    stamped = lambda name, project, file: [float(value) for value in machine.succeed(f"cat {scratch(name, project)}/{file} 2>/dev/null || true").split()]
    # Each small job's stamped run lies inside the time it held its memory, which begins earlier and ends later
    runs = []
    for name, project in (("feed1", "alpha"), ("feed2", "beta")):
        begun, ended = stamped(name, project, "starts"), stamped(name, project, "ends")
        runs += [(start, ended[index] if (index < len(ended)) else float("inf")) for index, start in enumerate(begun)]
    starts = sorted(start for start, _ in runs)
    passing = [value for value in starts if ((queued + memoryWait + 2 * pace) < value < started)]
    # The big job took its memory after it asked, and within the time a job needs to start before it wrote 'started'
    window = (max(queued, started - 3 * pace), started)
    covered = window[0]
    for start, end in sorted(runs):
        if (start <= covered):
            covered = max(covered, end)
    busy = (covered >= window[1])
    early = (started - queued < memoryWait - 1)
    print("M5: waited", started - queued, "early:", early, "small runs:", [(round(start - queued, 1), round(end - queued, 1)) for start, end in sorted(runs)], "passing:", passing, machine.succeed("cat /tmp/m5big"))
    assert "big=0" in machine.succeed("cat /tmp/m5big")
    # Before the gate it may start only when both small jobs had truly given back their memory: never while their stamped runs
    # covered the whole moment it could have taken it. After the gate it waited at most one small job's run and the time to start
    if early:
        assert not busy, ("the big job started early while the small jobs held all memory", window, sorted(runs))
    assert started - queued <= memoryWait + 3 * pace + 6 * pace, (queued, started)
    assert passing == [], passing
    # Control: when the gate decided, small jobs kept starting while it waited, at least three; a big job that found all memory
    # free in the stream's first shared gap waited for none
    if not early:
        assert len([value for value in starts if (queued < value < started)]) >= 3, starts

with case("M6: the gate is no turnstile: held at most memoryWaitSeconds, then the big job is refused; running jobs go on, waiting ones start") as afterwards:
    afterwards.append(lambda: openGate("m6-end", "m6long"))
    background(worker("m6long", f"queue run --memory 256M -- bash -c {shlex.quote('touch $WORKER_SCRATCH/running; ' + gate('m6-end'))}"), "/tmp/m6long")
    machine.wait_until_succeeds(f"test -e {scratch('m6long')}/running", timeout=30 * pace)
    big = 'date +%s.%N > $WORKER_SCRATCH/queued; queue run --memory 512M -- echo big-ran; echo "big=$?"; date +%s.%N > $WORKER_SCRATCH/answered'
    background(worker("m6big", big, "beta"), "/tmp/m6big")
    # A small job that arrives while the big one holds the gate
    machine.wait_until_succeeds("! flock -n /run/worker-queue/memory-gate true", timeout=(memoryWait + 15 * pace))
    # On the machine's clock, as the jobs' own times: the driver's clock also counts any time its host was stopped
    held = float(machine.succeed("date +%s.%N"))
    small = "date +%s.%N > $WORKER_SCRATCH/asked; queue run --memory 64M -- bash -c 'date +%s.%N > $WORKER_SCRATCH/started'; echo \"small=$?\""
    background(worker("m6small", small), "/tmp/m6small")
    machine.wait_until_succeeds("grep -q big= /tmp/m6big", timeout=(memoryWait + 15 * pace) * 2)
    machine.wait_until_succeeds("grep -q small= /tmp/m6small", timeout=15 * pace)
    out = machine.succeed("cat /tmp/m6big")
    queued, answered = stamp("m6big", "queued", "beta"), stamp("m6big", "answered", "beta")
    freed = answered
    asked, started = stamp("m6small", "asked"), stamp("m6small", "started")
    longRuns = jobUnits("m6long") != []
    print("M6:", out, "big answered after", answered - queued, "s; gate seen held for", freed - held, "s; small waited", started - asked, "s, started", started - answered, "s after the refusal; long job still running:", longRuns)
    assert "big=2" in out and "big-ran" not in out and "memoryWaitSeconds" in out and "256 MiB reserved" in out, out
    # The worst case: the gate is held for memoryWaitSeconds, after the job waited as long without it
    assert (2 * memoryWait - 1) <= (answered - queued) <= (2 * memoryWait + 5 * pace), (queued, answered)
    assert (freed - held) <= memoryWait + 3 * pace, (held, freed)
    # Meanwhile: the running job went on, and the small one waited at the gate and started as soon as it was given back
    assert longRuns
    assert "small=0" in machine.succeed("cat /tmp/m6small") and (answered - 1) <= started <= (answered + 3 * pace), (answered, started)
    assert not taken("memory-gate")
    openGate("m6-end", "m6long")
    sandboxEnded("m6long")

with case("M7: exclusive reserves the whole budget; it waits at most exclusiveWaitSeconds, then gives the turnstile back and others start") as afterwards:
    afterwards.append(lambda: openGate("m7-end", "m7hold"))
    # Control: on an empty machine it runs, with the whole budget as its reservation
    out = machine.succeed(worker("m7ex", 'queue exclusive -- echo ex-alone; echo "alone=$?"', "beta") + " 2>&1")
    assert "ex-alone" in out and "alone=0" in out and records("m7ex", "beta")[-1]["memory_reserved"] == budget, (out, records("m7ex", "beta"))
    background(worker("m7hold", f"queue run -- bash -c {shlex.quote('touch $WORKER_SCRATCH/running; ' + gate('m7-end'))}"), "/tmp/m7hold")
    machine.wait_until_succeeds(f"test -e {scratch('m7hold')}/running", timeout=30 * pace)
    ex = 'date +%s.%N > $WORKER_SCRATCH/asked; queue exclusive -- echo ex-ran; echo "ex=$?"; date +%s.%N > $WORKER_SCRATCH/answered'
    background(worker("m7ex", ex, "beta"), "/tmp/m7ex")
    machine.wait_until_succeeds("! flock -n /run/worker-queue/turnstile true", timeout=30 * pace)
    # While it waits it holds new jobs back, as before
    background(worker("m7next", "queue run -- bash -c 'date +%s.%N > $WORKER_SCRATCH/started'; echo \"next=$?\""), "/tmp/m7next")
    machine.wait_until_succeeds("grep -q ex= /tmp/m7ex", timeout=(exclusiveWait + 20 * pace))
    machine.wait_until_succeeds("grep -q next= /tmp/m7next", timeout=15 * pace)
    out = machine.succeed("cat /tmp/m7ex")
    asked, answered, started = stamp("m7ex", "asked", "beta"), stamp("m7ex", "answered", "beta"), stamp("m7next", "started")
    print("M7:", out, "refused after", answered - asked, "s; the next job started", started - answered, "s after")
    assert "ex=2" in out and "ex-ran" not in out and "exclusiveWaitSeconds" in out and "--memory" in out, out
    assert (exclusiveWait - 1) <= (answered - asked) <= (exclusiveWait + 5 * pace), (asked, answered)
    assert (answered - 1) <= started <= (answered + 3 * pace), (answered, started)
    assert not taken("turnstile") and taken("heavy"), "the turnstile is free and the running job still holds the machine shared"
    openGate("m7-end", "m7hold")
    sandboxEnded("m7hold")

with case("M8: every role's text says when to use --memory, --parallel, timing and exclusive"):
    files = machine.succeed("grep -o '/nix/store/[^ ]*worker-role-[a-z-]*\\.md' $(readlink -f $(command -v worker-shell)) | sort -u").split()
    print("M8:", files)
    assert len(files) == 4, files
    for file in files:
        text = machine.succeed(f"cat {file}")
        for phrase in ("--memory", "--parallel", "queue timing", roleParagraph):
            assert phrase in text, (file, phrase)

with case("M9: agents and the preparation of their copies may swap up to agentsSwap; jobs and brokers may not") as afterwards:
    swapOf = lambda unit: machine.succeed(asUser(f"systemctl --user show -p MemorySwapMax --value {shlex.quote(unit)}")).strip()
    allowed = str(128 * 2**20)
    assert swapOf("workers.slice") == allowed, swapOf("workers.slice")
    assert swapOf("workers-agents.slice") == allowed, swapOf("workers-agents.slice")
    for unit in ("workers-jobs.slice", "workers-timing.slice", "workers-brokers.slice"):
        assert swapOf(unit) == "0", (unit, swapOf(unit))
    # A running session's own scope allows the same; its broker's does not
    background(worker("m9", "touch $WORKER_SCRATCH/m9-up; until [ -e $WORKER_SCRATCH/m9-end ]; do sleep 0.2; done"), "/tmp/m9.log")
    afterwards.append(lambda: machine.succeed(asUser(f"touch {scratch('m9')}/m9-end")))
    machine.wait_until_succeeds(asUser(f"test -e {scratch('m9')}/m9-up"), timeout=60)
    assert swapOf("worker:alpha:b1:m9.scope") == allowed, swapOf("worker:alpha:b1:m9.scope")
    assert swapOf("broker-worker:alpha:b1:m9.service") == "0", swapOf("broker-worker:alpha:b1:m9.service")
    # Preparing a copy clones the whole history; it lasts too briefly to catch, so the launcher's own command is read
    launcher = machine.succeed("readlink -f $(command -v worker-shell)").strip()
    preparation = machine.succeed(f"grep -o 'Preparation of.*MemorySwapMax=[^ ]*' {launcher}")
    assert preparation.strip().endswith("MemorySwapMax=128M"), preparation

assert failures == [], "\n".join(failures)
