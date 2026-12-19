# The launcher runs this outside the manager's read-only instructions mount. Only Pi inherits the connected socket
import contextlib
import fcntl
import hashlib
import json
import os
import runpy
import socket
import stat
import sys
from typing import Annotated

# Use the approval program's exact name and selector grammar, without running its command
approval = runpy.run_path(sys.argv[1])
limit = int(sys.argv[3])
directory = os.O_DIRECTORY | os.O_NOFOLLOW | os.O_RDONLY


def contract(
    content: Annotated[str, "The original or revised task"],
):
    """A revision may change the explanation but not the identity or tests"""
    if not isinstance(content, str) or (len(content.encode()) > limit) or ("\0" in content):
        raise ValueError("give a complete text task within the task size limit")
    _lines_ = content.split("\n")
    if (len(_lines_) < 4):
        raise ValueError("start the task with branch, name and role lines")
    _branch_, _name_, _role_ = [_line_.partition(": ")[2] for _line_ in _lines_[:3]]
    if (_lines_[:3] != [f"branch: {_branch_}", f"name: {_name_}", f"role: {_role_}"]):
        raise ValueError("invalid task headers")
    if not all(approval["NAME"].fullmatch(_word_) for _word_ in (_branch_, _name_)):
        raise ValueError("invalid branch or worker name")
    if ((_branch_ in ("manager", "archive", "instructions", "knowledge", "plain", "old")) or (_role_ not in ("implementer", "reviewer", "deep-reviewer"))):
        raise ValueError("reserved branch or invalid worker role")
    # NAME excludes all other forbidden Git characters. Only implementers get a worker branch
    _refs_ = (_branch_, _name_) if (_role_ == "implementer") else (_branch_,)
    if ((_branch_ == "HEAD") or any(((".." in _word_) or _word_.endswith((".", ".lock"))) for _word_ in _refs_)):
        raise ValueError("invalid Git branch or implementer name")
    if ((_role_ == "implementer") and (_branch_ == sys.argv[4])):
        raise ValueError("implementers work on side branches")
    _tests_ = approval["taskTests"](content.encode(), _name_)
    if not any(_line_.strip() for _line_ in _lines_[3 + len(_tests_):]):
        raise ValueError("the task needs a body after its selectors")
    return _branch_, _name_, _role_, _tests_


def publish(
    root: Annotated[int, "Pinned instructions folder"],
    draft: Annotated[str, "Manager's original task"],
    content: Annotated[str, "Task accepted by both critics"],
    previous: Annotated[str | None, "Expected digest when replacing a different task"] = None,
):
    _contract_ = contract(draft)
    if (_contract_ != contract(content)):
        raise ValueError("the revision changed the task headers or selectors")
    _branch_, _name_, _, _ = _contract_
    _target_ = f"{_name_}.md"
    _bytes_ = content.encode()
    _digest_ = hashlib.sha256(_bytes_).hexdigest()

    # Serialise only the short compare-and-replace operation, never the model calls
    with contextlib.suppress(FileExistsError):
        os.mkdir(_branch_, 0o700, dir_fd=root)
    _folder_ = os.open(_branch_, directory, dir_fd=root)
    try:
        fcntl.flock(_folder_, fcntl.LOCK_EX)
        _old_ = None
        _stat_ = None
        try:
            _fd_ = os.open(_target_, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_NOCTTY, dir_fd=_folder_)
        except FileNotFoundError:
            if (previous is not None):
                raise ValueError("the task to replace is missing")
        else:
            with os.fdopen(_fd_, "rb") as _file_:
                _stat_ = os.fstat(_fd_)
                if not stat.S_ISREG(_stat_.st_mode) or (_stat_.st_size > limit):
                    raise ValueError("invalid existing task")
                _old_ = hashlib.sha256(_file_.read(limit + 1)).hexdigest()
            if ((previous != _old_) and ((previous is not None) or (_old_ != _digest_))):
                raise ValueError("read the current task and supply its SHA-256 before replacing it")

        # Check the advertised names again under the lock, not only the original file descriptors
        def checkNames():
            if not os.path.samestat(os.fstat(_folder_), os.stat(_branch_, dir_fd=root, follow_symlinks=False)):
                raise ValueError("the task folder changed during publication")
            try:
                _current_ = os.stat(_target_, dir_fd=_folder_, follow_symlinks=False)
            except FileNotFoundError:
                if (_stat_ is None):
                    return
                raise
            if ((_stat_ is None) or not os.path.samestat(_stat_, _current_) or (_stat_.st_ctime_ns != _current_.st_ctime_ns)):
                raise ValueError("the task changed during publication")

        # A receipt is a second name for the same inode, keyed by its content. A single rename commits the task
        _receipt_ = f".{_name_}.review.{_digest_}"
        _result_ = {"task": f"{_branch_}/{_name_}.md", "hash": _digest_}
        # The lock makes this staging name private to one writer. Discard abandoned metadata, never reuse its contents
        _temporary_ = f".{_name_}.pending"
        checkNames()
        for _path_ in (_temporary_, _receipt_):
            try:
                _entry_ = os.stat(_path_, dir_fd=_folder_, follow_symlinks=False)
            except FileNotFoundError:
                continue
            if not stat.S_ISREG(_entry_.st_mode):
                raise ValueError(f"invalid staging file or receipt: {_path_}")
            _same_ = ((_stat_ is not None) and os.path.samestat(_stat_, _entry_))
            if (_same_ and (_path_ == _receipt_) and (_old_ == _digest_)):
                return _result_
            os.unlink(_path_, dir_fd=_folder_)
            if _same_:
                # Removing an obsolete hard link also changes the task's ctime
                _current_ = os.stat(_target_, dir_fd=_folder_, follow_symlinks=False)
                if not os.path.samestat(_stat_, _current_):
                    raise ValueError("the task changed during publication")
                _stat_ = _current_

        if (_old_ == _digest_):
            # Recheck a legacy or restored task without replacing its inode
            checkNames()
            os.link(_target_, _receipt_, src_dir_fd=_folder_, dst_dir_fd=_folder_, follow_symlinks=False)
            return _result_

        _fd_ = os.open(_temporary_, os.O_CREAT | os.O_WRONLY | os.O_EXCL, 0o600, dir_fd=_folder_)
        try:
            with os.fdopen(_fd_, "wb") as _file_:
                _file_.write(_bytes_)
            os.link(_temporary_, _receipt_, src_dir_fd=_folder_, dst_dir_fd=_folder_)
            try:
                checkNames()
                os.replace(_temporary_, _target_, src_dir_fd=_folder_, dst_dir_fd=_folder_)
            except (OSError, ValueError):
                os.unlink(_receipt_, dir_fd=_folder_)
                raise
            if _old_:
                try:
                    os.unlink(f".{_name_}.review.{_old_}", dir_fd=_folder_)
                except FileNotFoundError:
                    pass  # A legacy task had no receipt
                except OSError as _failure_:
                    print(f"published {_target_}, but could not remove its obsolete receipt: {_failure_}", file=sys.stderr)
        finally:
            with contextlib.suppress(FileNotFoundError):
                os.unlink(_temporary_, dir_fd=_folder_)
    finally:
        os.close(_folder_)
    return _result_


def main():
    # No listening address, reusable token, writable bind or new broker request. Node does not pass fd 3 to its tools
    _client_, _server_ = socket.socketpair()
    if os.fork():
        _server_.close()
        os.dup2(_client_.fileno(), 3, inheritable=True)
        os.set_inheritable(3, True)
        os.execvp(sys.argv[5], sys.argv[5:])
    _client_.close()
    _root_ = os.open(sys.argv[2], directory)
    # Two JSON strings, at most six bytes per byte of input after escaping, plus the digest and field names
    _bound_ = 12 * limit + 512
    with _server_, _server_.makefile("rb") as _requests_:
        while (_line_ := _requests_.readline(_bound_)):
            if not _line_.endswith(b"\n"):
                raise ValueError("oversized or incomplete task request")
            try:
                _result_ = publish(_root_, **json.loads(_line_))
            except (OSError, ValueError, TypeError, approval["Refused"]) as _failure_:
                _result_ = {"error": str(_failure_)[:256]}
            _server_.sendall(json.dumps(_result_).encode() + b"\n")


if (__name__ == "__main__"):
    main()
