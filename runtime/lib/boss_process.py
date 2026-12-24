#!/usr/bin/env python3
"""Own a runtime test attempt until its process group has settled."""

import datetime
import fcntl
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import uuid


POLL = 0.1
ACTIVE_TEST_STATES = {"waiting_suite_lock", "running", "stopping", "recovery_required"}


def timestamp():
    return datetime.datetime.now().astimezone().isoformat(timespec="seconds")


def write_json(path, data):
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as file:
        temporary = Path(file.name)
        try:
            json.dump(data, file)
            file.close()
            temporary.replace(path)
        finally:
            temporary.unlink(missing_ok=True)


def group_running(group):
    if not group:
        return False
    try:
        os.killpg(group, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        # macOS answers EPERM for a group that has just ended and only holds
        # a process awaiting reaping. The process table decides below.
        pass
    # A dead process awaiting reaping does not hold a lock or run code.
    rows = subprocess.check_output(["ps", "-axo", "pgid=,stat="], text=True)
    return any(
        fields[0] == str(group) and not fields[1].startswith("Z")
        for line in rows.splitlines()
        if len(fields := line.split()) >= 2
    )


def settle_group(child):
    for sig in (signal.SIGTERM, signal.SIGKILL):
        child.poll()
        if not group_running(child.pid):
            return True
        try:
            os.killpg(child.pid, sig)
        except (ProcessLookupError, PermissionError):
            # Gone, or on macOS just ended (EPERM); group_running decides.
            pass
        deadline = time.monotonic() + 2
        while time.monotonic() < deadline:
            child.poll()
            if not group_running(child.pid):
                return True
            time.sleep(POLL)
    return False


def run_test(project, change, command, timeout, log_path, lock_path, lock_wait, owner):
    state_dir = project / ".boss"
    operation_path = state_dir / "test-operation.json"
    stopped = False

    def request_stop(_sig, _frame):
        nonlocal stopped
        stopped = True

    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, request_stop)

    def cancelled():
        return (
            stopped
            or (state_dir / "stop").exists()
            or (os.environ.get("BOSS_SUPERVISED") == "1"
                and read_token(state_dir / "supervisor.stop")
                not in ("", os.environ.get("BOSS_SUPERVISOR_STOP_BASELINE", "")))
        )

    operation = {
        "kind": "test", "change": change, "log": log_path,
        "timeout_s": timeout, "lock_wait_started_at": None, "started_at": None,
        "owner_pid": owner, "process_group": None,
    }

    def publish(status, **fields):
        operation.update(status=status, **fields)
        write_json(operation_path, operation)

    def finish(status, code):
        publish(status, finished_at=timestamp(), exit_code=code)
        return status, code

    suite_lock = None
    descriptors = []
    try:
        os.fstat(8)
    except OSError:
        pass
    else:
        descriptors.append(8)
    try:
        if lock_path:
            lock_path = Path(lock_path)
            lock_path.parent.mkdir(parents=True, exist_ok=True)
            suite_lock = lock_path.open("a+")
            deadline = time.monotonic() + lock_wait
            waiting = False
            while not cancelled():
                try:
                    fcntl.flock(suite_lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    if not waiting:
                        suite_lock.seek(0)
                        try:
                            holder = json.load(suite_lock)
                        except ValueError:
                            holder = None
                        publish("waiting_suite_lock", holder=holder, lock_wait_started_at=timestamp())
                        waiting = True
                    if time.monotonic() >= deadline:
                        return finish("suite_busy", 1)
                    time.sleep(POLL)
            if not cancelled():
                suite_lock.seek(0)
                suite_lock.truncate()
                json.dump({"pid": os.getpid(), "project": str(project), "change": change,
                           "command": command, "started": timestamp()}, suite_lock)
                suite_lock.flush()

        if cancelled():
            return finish("interrupted", 130)

        with open(log_path, "ab") as log:
            # Keep the leased locks in the test group even if its controller
            # is killed. Regular helpers and worker tabs never inherit them.
            if suite_lock is not None:
                descriptors.append(suite_lock.fileno())
            with subprocess.Popen(
                ["bash", "-c", 'read -r go || exit 125; exec bash -c "$1" </dev/null',
                 "boss-test", command],
                cwd=project, stdin=subprocess.PIPE, stdout=log, stderr=subprocess.STDOUT,
                start_new_session=True, pass_fds=descriptors,
            ) as child:
                try:
                    publish("running", started_at=timestamp(), started_epoch=int(time.time()),
                            process_group=child.pid, holder=None)
                    deadline = time.monotonic() + timeout
                    if not cancelled():
                        child.stdin.write(b"go\n")
                    child.stdin.close()
                    while child.poll() is None and not cancelled() and time.monotonic() < deadline:
                        time.sleep(POLL)
                    if cancelled() or child.returncode is None:
                        status, code = ("interrupted", 130) if cancelled() else ("finished", 124)
                        publish("stopping")
                    else:
                        status, code = "finished", child.returncode
                        if code < 0:
                            code = 128 - code
                finally:
                    settled = settle_group(child)
                if not settled:
                    return finish("recovery_required", 1)
                return finish(status, code)
    finally:
        if suite_lock is not None:
            suite_lock.close()


def reconcile_test(path):
    try:
        operation = json.loads(path.read_text())
    except FileNotFoundError:
        return 0
    if operation["status"] in ACTIVE_TEST_STATES:
        if group_running(operation["process_group"]):
            return 1
        operation.update(status="interrupted", finished_at=timestamp(), exit_code=130)
        write_json(path, operation)
    return 0


def read_record(path):
    try:
        data = json.loads(path.read_text())
    except (FileNotFoundError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


def read_token(path):
    try:
        return path.read_text().strip()
    except FileNotFoundError:
        return ""


def pid_is_live(pid):
    if not pid:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


def lock_status(path):
    """Return whether the lock is held and the recorded PID when readable."""
    directory_pid = Path(f"{path}.d/pid")
    if directory_pid.is_file():
        token = read_token(directory_pid)
        pid = int(token) if token.isdecimal() and int(token) > 0 else None
        return pid_is_live(pid), pid
    try:
        with path.open() as file:
            try:
                fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                token = file.read().strip()
                return True, int(token) if token.isdecimal() and int(token) > 0 else None
    except FileNotFoundError:
        pass
    return False, None


def start_queue(project, binary, timeout):
    state_dir = project / ".boss"
    state_dir.mkdir(exist_ok=True)
    supervisor_path = state_dir / "supervisor.json"
    stop_path = state_dir / "supervisor.stop"
    initial = read_record(supervisor_path)
    stop_baseline = read_token(stop_path)
    deadline = time.monotonic() + timeout

    def result(action, state):
        return {"project": str(project), **state, "action": action}

    def read_owner():
        held, pid = lock_status(state_dir / "supervisor.lock")
        state = read_record(supervisor_path)
        if held and pid_is_live(pid) and state.get("pid") == pid:
            if read_token(stop_path) not in ("", state.get("stop_baseline", "")):
                state["status"] = "stopping"
            return result("existing", state), held
        return None, held

    with (state_dir / "queue-start.lock").open("a") as admission:
        while time.monotonic() < deadline:
            try:
                fcntl.flock(admission, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                time.sleep(POLL)
        else:
            return result("failed", {"status": "startup_timeout"})
        while time.monotonic() < deadline:
            owner, locked = read_owner()
            if owner:
                return owner
            if not locked:
                break
            time.sleep(POLL)
        else:
            return result("failed", {"status": "startup_timeout"})

        previous = read_record(supervisor_path)
        if (previous.get("launch_id") and previous.get("launch_id") != initial.get("launch_id")
                and previous.get("status") in {"queue_drained", "stopped", "failed"}):
            return result("existing", previous)

        if read_token(stop_path) != stop_baseline:
            return result("cancelled", {"mode": "queue", "status": "stopped"})
        held, pid = lock_status(state_dir / "run.lock")
        if held:
            state = read_record(state_dir / "state.json")
            return result("existing", {
                "mode": "foreground", "pid": pid,
                "status": state.get("status", "running") if pid_is_live(pid) else "waiting_run_lock",
            })

        launch_id = uuid.uuid4().hex
        run_id = launch_id
        if (previous.get("mode") == "queue" and previous.get("run_id")
                and previous.get("status") not in {"queue_drained", "stopped"}
                and previous.get("stop_baseline", "") == stop_baseline):
            run_id = previous["run_id"]
        log_path = state_dir / "supervisor-start.log"
        with log_path.open("w") as log:
            child = subprocess.Popen(
                ["bash", binary, "supervise", "--project", str(project)],
                cwd=project, start_new_session=True, stdin=subprocess.DEVNULL,
                stdout=log, stderr=subprocess.STDOUT,
                env={**os.environ, "BOSS_QUEUE_LAUNCH_ID": run_id,
                     "BOSS_QUEUE_START_ID": launch_id, "BOSS_SUPERVISOR_STOP_BASELINE": stop_baseline},
            )
        while time.monotonic() < deadline:
            state = read_record(supervisor_path)
            owner, locked = read_owner()
            if state.get("launch_id") == launch_id:
                if owner or state.get("status") in {"queue_drained", "stopped", "failed"}:
                    return result("started", owner or state)
            if child.poll() is not None:
                if owner:
                    return owner
                if not locked:
                    return result("failed", {"status": "startup_failed", "log": str(log_path)})
            time.sleep(POLL)
        if child.poll() is None:
            child.terminate()
        return result("failed", {"status": "startup_timeout", "log": str(log_path)})


def main(args):
    if args[0] == "supervisor-child":
        if os.getpgrp() != os.getpid():
            os.setsid()
        os.execvp("bash", ["bash", *args[1:]])
    if args[0] == "reconcile-test":
        return reconcile_test(Path(args[1]))
    if args[0] == "start-queue":
        print(json.dumps(start_queue(Path(args[1]), args[2], float(args[3]))))
        return 0
    if args[0] == "queue-view":
        _, project, binary, run_id = args
        try:
            with (Path(project) / ".boss/queue-view.lock").open("a") as admission:
                deadline = time.monotonic() + 8
                while True:
                    try:
                        fcntl.flock(admission, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        break
                    except BlockingIOError:
                        if time.monotonic() >= deadline:
                            raise TimeoutError("status tab admission timed out") from None
                        time.sleep(POLL)
                result = subprocess.run(
                    ["bash", binary, "__queue-view-open", project, run_id],
                    capture_output=True, text=True, timeout=8,
                )
            if result.returncode:
                print(json.dumps({"status": "unavailable", "reason": result.stderr.strip()[:500]}))
            else:
                print(result.stdout.strip())
        except (OSError, subprocess.TimeoutExpired) as error:
            print(json.dumps({"status": "unavailable", "reason": str(error)}))
        return 0
    _, project, change, command, timeout, log, lock, lock_wait, owner = args
    status, code = run_test(Path(project), change, command, int(timeout), log, lock,
                            int(lock_wait), int(owner))
    print(json.dumps({"status": status, "exit_code": code}))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        print(f"boss test controller: {error}", file=sys.stderr)
        sys.exit(1)
