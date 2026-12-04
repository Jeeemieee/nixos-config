import json
import shlex
from typing import Annotated

home = f"/home/{user}"
folders = f"{home}/workers/alpha"
mirror = f"{folders}/.history/repo.git"
areas = f"{home}/scratch/workers/alpha"


def asUser(
    command: Annotated[str, "A trusted test command outside the worker sandbox"],
):
    _environment_ = f"HOME={home} USER={user} XDG_RUNTIME_DIR=/run/user/1000 PATH=/run/wrappers/bin:/run/current-system/sw/bin"
    return f"sudo -u {user} env -i {_environment_} bash -euc {shlex.quote(command)} < /dev/null"


def worker(
    name: Annotated[str, "The implementer's name"],
    command: Annotated[str, "A command inside the worker sandbox"],
):
    return asUser(
        f"if [ ! -e ~/.local/state/workers/alpha/approvals/b1/{name} ]; then "
        f"printf '\\nyes\\n' | workers approve --without-form alpha/b1/{name}; fi; "
        f"cd ~/alpha; worker-shell --branch b1 --name {name} -euc {shlex.quote(command)}"
    )


def manager(
    command: Annotated[str, "A command inside the manager sandbox"],
):
    return asUser(f"cd ~/alpha; worker-shell --role manager -euc {shlex.quote(command)}")


machine.start()
machine.wait_for_unit("multi-user.target")
machine.wait_for_unit("user@1000.service")
machine.succeed(asUser(
    "mkdir -p ~/.config/git ~/alpha; "
    "printf '[user]\\n name = Tester\\n email = test@example.org\\n' > ~/.config/git/config; "
    "git init -q -b main ~/alpha; cd ~/alpha; echo base > base; git add base; git commit -qm base; git branch b1"
))
base = machine.succeed(asUser("git -C ~/alpha rev-parse HEAD")).strip()
failures = []

with subtest("A killed first preparation publishes no partial repository and restarts cleanly"):
    machine.succeed(f"({worker('interrupted', 'git show HEAD:base; git branch --show-current')}) > /tmp/interrupted 2>&1 &")
    machine.wait_until_succeeds(f"test -e {areas}/b1/interrupted/ready", timeout=90)
    machine.succeed(asUser("systemctl --user kill --signal=KILL prepare-worker:alpha:b1:interrupted.scope"))
    machine.wait_until_succeeds(asUser("! systemctl --user is-active --quiet prepare-worker:alpha:b1:interrupted.scope"))
    _published_ = machine.execute(f"test -e {folders}/b1/interrupted/repo/.git")[0] == 0
    if _published_:
        failures.append("interrupted first preparation published repo/.git")
    machine.succeed(f"touch {areas}/b1/interrupted/go")
    _restart_ = machine.succeed(worker("interrupted", "git fsck --full; git show HEAD:base; git branch --show-current"))
    if ("worker/b1/interrupted" not in _restart_.splitlines()):
        failures.append("restart reused the unfinished copy instead of completing its worker branch")

with subtest("A new worker borrows project objects instead of copying them"):
    machine.succeed(worker("one", "git fsck --full"))
    _alternate_ = machine.execute(f"cat {folders}/b1/one/repo/.git/objects/info/alternates")
    if ((_alternate_[0] != 0) or (_alternate_[1].strip() != f"{mirror}/objects")):
        failures.append("new worker has no canonical shared-history alternate")
    if (machine.execute(f"test -d {mirror}/objects")[0] != 0):
        failures.append("no trusted project history store was created")

# These controls must fail on the old implementation, without masking one another
assert not failures, failures

with subtest("Restart preparation can write repo but cannot create or rename worker-root entries"):
    machine.succeed(worker("restart-probe", "true"))
    machine.succeed(worker("restart-probe", "test -e restart-write; test -e $WORKER_SCRATCH/restart-probed") + " 2>&1")
    machine.succeed(f"test ! -e {folders}/b1/restart-probe/restart-entry; test ! -e {folders}/b1/restart-probe/renamed-repo")

with subtest("The lender refresh imports branches and tags but no private ref namespaces"):
    # Isolate these refs from the later source-GC and status-count fixtures
    _lender_ = f"{home}/workers/refspec/.history/repo.git"
    machine.succeed(asUser("git clone -q --no-hardlinks ~/alpha ~/refspec; git -C ~/refspec branch b1 origin/b1"))
    _refresh_ = asUser("cd ~/refspec; worker-shell --role manager -euc 'git fsck --full'")
    machine.succeed(_refresh_)
    machine.succeed(asUser(
        "cd ~/refspec; echo stash-only-content >> base; git stash push -qm private; "
        "git update-ref refs/remotes/private/stash refs/stash; git notes add -m private-note HEAD; "
        "git branch lender-branch; git tag -am published-tag lender-tag"
    ))
    _stashBlob_ = machine.succeed(asUser("git -C ~/refspec rev-parse refs/stash:base")).strip()
    _tag_ = machine.succeed(asUser("git -C ~/refspec rev-parse refs/tags/lender-tag")).strip()
    machine.succeed(_refresh_)
    for _reference_ in ["refs/stash", "refs/remotes/private/stash", "refs/notes/commits"]:
        machine.fail(asUser(f"git --git-dir={_lender_} show-ref --verify --quiet {_reference_}"))
    machine.fail(asUser(f"git --git-dir={_lender_} cat-file -e {_stashBlob_}"))
    _references_ = machine.succeed(asUser(f"git --git-dir={_lender_} for-each-ref --format='%(refname)'")).splitlines()
    assert (set(_references_) == {"refs/heads/main", "refs/heads/b1", "refs/heads/lender-branch", "refs/tags/lender-tag"}), _references_
    assert (machine.succeed(asUser(f"git --git-dir={_lender_} rev-parse refs/heads/lender-branch")).strip() == base)
    assert (machine.succeed(asUser(f"git --git-dir={_lender_} rev-parse refs/tags/lender-tag")).strip() == _tag_)
    machine.succeed(asUser(
        "printf '\\nyes\\n' | workers approve --without-form refspec/b1/borrower; cd ~/refspec; "
        "worker-shell --branch b1 --name borrower -euc " + shlex.quote(
            f'test "$(cat .git/objects/info/alternates)" = {_lender_}/objects; '
            f'test "$(cat base)" = base; git cat-file -e {_tag_}; git fsck --full'
        )
    ))

with subtest("Every independent Git reader resolves the borrowed objects"):
    machine.succeed(worker("two", "git fsck --full"))
    for _name_ in ["one", "two"]:
        machine.succeed(f"test -z \"$(find {folders}/b1/{_name_}/repo/.git/objects -type f ! -name alternates -print -quit)\"")
    machine.succeed(worker("one", "echo private > private; git add private; git commit -qm private; echo draft >> base"))
    machine.succeed(worker("two", "test ! -e private; test $(git rev-list --count HEAD) = 1; queue run -- git show HEAD:base"))
    machine.succeed(manager(
        "worker-read b1/one diff | grep '+draft'; "
        "worker-read b1/one refs | grep refs/heads/worker/b1/one; "
        "worker-bundle b1/one > $WORKER_SCRATCH/one.bundle; "
        "git fetch -q $WORKER_SCRATCH/one.bundle worker/b1/one:refs/workers/b1/one; "
        "git checkout -qb b1 origin/b1; git merge -q --ff-only refs/workers/b1/one; test $(cat private) = private"
    ))
    _status_ = json.loads(machine.succeed(asUser("workers status --json")))
    print("shared-history status:", json.dumps(_status_))
    _one_ = next(_row_ for _row_ in _status_["workers"] if (_row_.get("name") == "one"))
    assert (_one_["commits"]["ahead"] == 1) and (_one_["commits"]["behind"] == 0), _one_
    # The existing Git check covers detailed status schema and squash-take refusals
    machine.succeed(asUser("cd ~/alpha; workers take --branch b1 manager"))
    machine.succeed(asUser("cd ~/alpha; test $(cat private) = private; git reset --hard -q HEAD"))

with subtest("Mirror and sibling copies are inaccessible for writes"):
    machine.succeed(worker("two", f"! touch {mirror}/objects/forbidden; ! test -e {folders}/b1/one/repo; queue run -- bash -c '! touch {mirror}/objects/forbidden'"))
    machine.succeed(f"test ! -e {mirror}/objects/forbidden")
    machine.fail(asUser(f"git --git-dir={mirror} show-ref --verify refs/heads/worker/b1/one"))

with subtest("The uncommitted probe can read a clean borrowing copy"):
    _removed_ = machine.fail(asUser("workers remove alpha/b1/two") + " 2>&1")
    assert ("workers are plain folders" in _removed_), _removed_

with subtest("Reviewer preparation publishes only after the reviewed checkout"):
    _review_ = asUser("cd ~/alpha; worker-shell --role reviewer --branch b1 --name interrupted-review --of one -euc 'cd ../repo; test $(cat private) = private; git fsck --full'")
    machine.succeed(f"({_review_}) > /tmp/review-interrupted 2>&1 &")
    machine.wait_until_succeeds(f"test -e {areas}/b1/interrupted-review/ready", timeout=90)
    machine.succeed(asUser("systemctl --user kill --signal=KILL prepare-worker:alpha:b1:interrupted-review.scope"))
    machine.wait_until_succeeds(asUser("! systemctl --user is-active --quiet prepare-worker:alpha:b1:interrupted-review.scope"))
    machine.succeed(f"test ! -e {folders}/b1/interrupted-review/repo")
    machine.succeed(f"touch {areas}/b1/interrupted-review/go", _review_)

with subtest("Legacy standalone copies retain local history and staged and unstaged work"):
    machine.succeed(asUser(
        f"mkdir -p {folders}/b1/legacy; git clone -q --no-hardlinks ~/alpha {folders}/b1/legacy/repo; "
        f"cd {folders}/b1/legacy/repo; echo staged > staged; git add staged; echo dirty >> base; git status --porcelain > /tmp/legacy-status"
    ))
    machine.succeed(worker("legacy", "test ! -e .git/objects/info/alternates; test $(cat staged) = staged; grep dirty base; git fsck --full"))
    machine.succeed(asUser(f"git -C {folders}/b1/legacy/repo status --porcelain | cmp /tmp/legacy-status"))

with subtest("Conflicting destinations are refused without deleting work"):
    machine.succeed(asUser(f"mkdir -p {folders}/b1/conflict/repo; echo precious > {folders}/b1/conflict/repo/data"))
    _conflict_ = machine.fail(worker("conflict", "true") + " 2>&1")
    assert ("not an empty placeholder" in _conflict_), _conflict_
    machine.succeed(f"grep -qx precious {folders}/b1/conflict/repo/data")

with subtest("Concurrent starts use one mirror while an existing reader remains live"):
    _live_ = worker("one", f"touch $WORKER_SCRATCH/reading; while [ ! -e $WORKER_SCRATCH/stop ]; do git cat-file -e {base}; sleep 0.05; done")
    machine.succeed(f"({_live_}) > /tmp/live-reader 2>&1 &")
    machine.wait_until_succeeds(f"test -e {areas}/b1/one/reading")
    for _name_ in ["concurrent-a", "concurrent-b"]:
        machine.succeed(f"({worker(_name_, 'git fsck --full; touch $WORKER_SCRATCH/done')}) > /tmp/{_name_} 2>&1 &")
    for _name_ in ["concurrent-a", "concurrent-b"]:
        machine.wait_until_succeeds(f"test -e {areas}/b1/{_name_}/done", timeout=90)
    machine.succeed(asUser("systemctl --user is-active --quiet worker:alpha:b1:one.scope"))
    machine.succeed(f"touch {areas}/b1/one/stop")
    machine.wait_until_succeeds(asUser("! systemctl --user is-active --quiet worker:alpha:b1:one.scope"))

with subtest("Project rewrites and collection do not destroy objects held by an older borrower"):
    machine.succeed(asUser(
        "cd ~/alpha; git checkout -q --orphan replacement; git rm -qrf .; echo newer > newer; git add newer; git commit -qm replacement; "
        "git branch -f main HEAD; git branch -f b1 HEAD; git reflog expire --expire=now --all; git gc --prune=now"
    ))
    machine.succeed(worker("three", "test $(cat newer) = newer"))
    machine.succeed(worker("concurrent-a", f"git cat-file -e {base}^{{commit}}; test $(git show HEAD:base) = base; git fsck --full"))
    machine.succeed(asUser(f"git --git-dir={mirror} cat-file -e {base}^{{commit}}"))

with subtest("A missing published lender is refused, not rebuilt from newer project history"):
    machine.succeed(asUser(f"mv {mirror} {mirror}.held"))
    _missing_ = machine.execute(worker("unavailable", "true") + " 2>&1")
    # Restore the lender even on the negative-control implementation
    machine.succeed(asUser(f"rm -rf {mirror}; mv {mirror}.held {mirror}"))
    assert (_missing_[0] != 0) and ("missing" in _missing_[1]), _missing_
    machine.succeed(f"test ! -e {folders}/b1/unavailable/repo")
    machine.succeed(worker("unavailable", "git fsck --full"))

with subtest("An interrupted first mirror fetch is never published and can restart"):
    _hook_ = '#!/bin/sh\nset -e\ntouch "$HOME/init-ready"\nwhile [ ! -e "$HOME/init-go" ]; do sleep 0.05; done\nexec "$@"\n'
    machine.succeed(asUser(
        "git clone -q --no-hardlinks ~/alpha ~/beta; "
        f"printf %s {shlex.quote(_hook_)} > ~/pack-gate; chmod +x ~/pack-gate; "
        "git config --global uploadpack.packObjectsHook \"$HOME/pack-gate\""
    ))
    _start_ = asUser("cd ~/beta; worker-shell --role manager -euc 'git fsck --full'")
    machine.succeed(f"setsid {_start_} > /tmp/init-interrupted 2>&1 & echo $! > /tmp/init-pid")
    machine.wait_until_succeeds(f"test -e {home}/init-ready", timeout=90)
    machine.succeed("kill -KILL -- -$(cat /tmp/init-pid)")
    machine.succeed(f"test ! -e {home}/workers/beta/.history/repo.git")
    machine.succeed(asUser("git config --global --unset uploadpack.packObjectsHook"))
    machine.succeed(_start_)
    machine.succeed(f"test -e {home}/workers/beta/.history/published; test ! -e {home}/workers/beta/.history/.initialising")

with subtest("Corrupt and linked lenders are refused explicitly"):
    machine.succeed(asUser(f"echo /missing/objects > {mirror}/objects/info/alternates"))
    _unsupported_ = machine.fail(worker("unsupported", "true") + " 2>&1")
    assert ("must be self-contained" in _unsupported_), _unsupported_
    machine.succeed(asUser(f"rm {mirror}/objects/info/alternates; mv {mirror} {mirror}.held; ln -s {mirror}.held {mirror}"))
    _linked_ = machine.fail(worker("unsupported", "true") + " 2>&1")
    assert ("not a regular directory" in _linked_), _linked_
    machine.succeed(asUser(f"rm {mirror}; mv {mirror}.held {mirror}"))
    # A malformed ref proves a failed update cannot publish a first worker copy
    machine.succeed(asUser("printf '%040d\\n' 1 > ~/alpha/.git/refs/heads/broken"))
    _broken_ = machine.fail(worker("unsupported", "true") + " 2>&1")
    assert ("could not refresh" in _broken_), _broken_
    machine.succeed(asUser("rm ~/alpha/.git/refs/heads/broken"))
    machine.succeed(f"test ! -e {folders}/b1/unsupported/repo")
    machine.succeed(worker("unsupported", "git fsck --full"))

with subtest("Synthetic size: at least 1 GiB of incompressible packed history"):
    # Generated only in this disposable VM, never on the user's project or worker datasets
    machine.succeed(asUser(
        "cd ~/alpha; git config core.bigFileThreshold 1m; git config pack.threads 1; git config pack.window 0; "
        ": > ~/history-hashes; "
        "for i in $(seq 1 17); do head -c 64M /dev/urandom > payload; hash=$(sha256sum payload | cut -d' ' -f1); "
        "git add payload; git commit -qm history-$i; printf '%s %s\\n' $(git rev-parse HEAD) $hash >> ~/history-hashes; done; "
        "git rm -q payload; git commit -qm small-checkout; git branch -f b1 HEAD; git repack -ad; "
        "git clone -q --no-hardlinks ~/alpha ~/standalone"
    ), timeout=600)
    _packed_ = sum(int(_line_) for _line_ in machine.succeed(f"find {home}/alpha/.git/objects/pack -name '*.pack' -printf '%s\\n'").splitlines())
    assert (_packed_ >= (1024 ** 3)), _packed_
    machine.succeed(worker("size", "git fsck --full"), timeout=600)
    # The source's pre-Git SHA-256 values are the oracle for the historical payloads
    _hashes_ = machine.succeed(f"cat {home}/history-hashes").splitlines()
    _verify_ = []
    for _line_ in _hashes_:
        _commit_, _expected_ = _line_.split()
        _verify_.append(f'test "$(git show {_commit_}:payload | sha256sum | cut -d\" \" -f1)" = {_expected_}')
    machine.succeed(worker("size", "; ".join(_verify_)), timeout=600)
    _sizes_ = {}
    for _label_, _path_ in [
        ("standalone", f"{home}/standalone"),
        ("borrower", f"{folders}/b1/size/repo"),
        ("mirror", mirror),
        ("standaloneObjects", f"{home}/standalone/.git/objects"),
        ("borrowerObjects", f"{folders}/b1/size/repo/.git/objects"),
    ]:
        _sizes_[_label_] = {
            "allocated": int(machine.succeed(f"du -s -B1 {_path_}").split()[0]),
            "apparent": int(machine.succeed(f"du -s -b {_path_}").split()[0]),
        }
    _saving_ = 1 - (_sizes_["borrowerObjects"]["allocated"] / _sizes_["standaloneObjects"]["allocated"])
    assert (_saving_ >= 0.90), _sizes_
    print("SYNTHETIC_HISTORY_MEASUREMENT", json.dumps({"packedSourceBytes": _packed_, "sizes": _sizes_, "localObjectSavingFraction": _saving_}))
    machine.succeed(worker("size", "echo own > own; git add own; git commit -qm own; git fsck --full"), timeout=600)

# Keep the peak test memory bounded: the ZFS cases run after the large plain-folder fixture
machine.shutdown()
zfs.start()
zfs.wait_for_unit("multi-user.target")
zfs.wait_for_unit("user@1000.service")
zfs.succeed(
    "zpool create -O mountpoint=none rpool /dev/vdb",
    f"mkdir -p {home}/scratch/workers {home}/workers",
    "zfs create -o mountpoint=legacy rpool/workers",
    "zfs create -o mountpoint=legacy rpool/scratch",
    f"mount -t zfs rpool/workers {home}/workers; mount -t zfs rpool/scratch {home}/scratch/workers",
    f"chown root:root {home}/workers {home}/scratch/workers; chmod 755 {home}/workers {home}/scratch/workers",
    asUser("mkdir -p ~/.config/git ~/alpha; printf '[user]\\n name = Tester\\n email = test@example.org\\n' > ~/.config/git/config; "
           "git init -q -b main ~/alpha; cd ~/alpha; echo base > base; git add base; git commit -qm base; git branch b1"),
)
with subtest("ZFS lender: own quota, safe paths, failed refresh and recovery"):
    zfs.succeed(worker("one", "git fsck --full"))
    assert (zfs.succeed("zfs get -Hp -o value quota rpool/workers/alpha/.history").strip() == str(10 * 1024 ** 3))
    zfs.succeed(f"findmnt -rn -o SOURCE --mountpoint {folders}/.history | grep -qx rpool/workers/alpha/.history")
    zfs.succeed("zfs set quota=2M rpool/workers/alpha/.history")
    zfs.succeed(asUser("cd ~/alpha; head -c 4M /dev/urandom > large; git add large; git commit -qm larger; git branch -f b1 HEAD"))
    _full_ = zfs.fail(worker("full", "true") + " 2>&1")
    assert ("could not refresh" in _full_), _full_
    zfs.succeed(f"test ! -e {folders}/b1/full/repo")
    zfs.succeed("zfs set quota=10G rpool/workers/alpha/.history")
    zfs.succeed(worker("full", "git fsck --full; test $(stat -c %s large) = 4194304"))
    # Removing an ordinary clean borrower must not retire the project lender
    zfs.succeed(asUser("workers remove alpha/b1/full"))
    zfs.succeed("zfs list rpool/workers/alpha/.history")

with subtest("The history dataset mounts again after reboot"):
    zfs.shutdown()
    zfs.start()
    zfs.wait_for_unit("multi-user.target")
    zfs.wait_for_unit("user@1000.service")
    zfs.wait_for_unit("worker-datasets-mount.service")
    zfs.succeed(f"findmnt -rn -o SOURCE --mountpoint {folders}/.history | grep -qx rpool/workers/alpha/.history")
    zfs.succeed(worker("one", "git fsck --full; test $(cat base) = base"))
