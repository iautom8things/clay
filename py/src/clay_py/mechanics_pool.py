"""Probing in parallel (docs/ASSEMBLY.md 3.5).

Manifold runs on TBB threads, which don't survive a plain fork, so the workers come from a
forkserver (a clean process) and get the parent's loaded meshes as float64 arrays, retaining
each body's exact or simplified policy. The
probes and the assembly sequence run there while the parent sweeps the moving joints.
"""

from clay_py import mechanics_catch as catch
from clay_py import mechanics_sequence as sequence
from clay_py.events import progress
from clay_py.mechanics_common import compliant, extra_links, ground_of, joints_of, limits_of, links_of
from clay_py.mechanics_states import build_states, portable, probe_group, to_probe
from clay_py.mechanics_world import build_groups, pack_bodies, unpack_bodies


def probe_all(groups, bodies, joints, states, limits, only: set[str] | None, pool=None, unverified=()) -> dict:
    """{(state name, group index): probe} for every group a state can change."""
    todo = to_probe(groups, states, only)
    out = {}
    if pool is None:
        for i, (st, g) in enumerate(todo):
            progress(f"probing {g.objects[0]} ({st.name})", i / max(1, len(todo)))
            out[(st.name, g.index)] = portable(probe_group(g, groups, bodies, joints, st, limits))
        return out
    jobs = [(tuple(sorted(unverified)), st.name, g.index) for st, g in todo]
    for i, (key, p) in enumerate(pool.imap_unordered(_work_probe, jobs)):
        progress(f"probed {groups[key[1]].objects[0]} ({key[0]})", (i + 1) / max(1, len(jobs)))
        out[key] = p
    return out


_WORKER: dict = {}


def _work_init(spec: dict, packed: list[dict] | dict) -> None:
    _WORKER.clear()
    if isinstance(packed, dict):
        from types import SimpleNamespace
        from clay_py import cut_connectors

        phase = "input"
        try:
            development = SimpleNamespace(data=packed["data"], hosts=range(packed["hosts"]),
                                          connectors=range(packed["keys"]))
            context = SimpleNamespace(snapshot=packed["snapshot"], bodies=packed["body_ids"])
            final_spec, bodies, evidence = cut_connectors._world_inputs(development, context, packed["outputs"], packed["out_dir"])
            jobs = cut_connectors._world_jobs(final_spec, bodies)
            phase = "initialization"
            vertices = pack_bodies(bodies)
            restored = unpack_bodies(vertices)
            _WORKER.update(spec={**final_spec, "deadline": spec["deadline"]}, bodies=restored, worlds={}, jobs=jobs,
                           evidence=evidence, transport=[{"id": p["id"], "accuracy": p["accuracy"],
                                                        "dtype": str(p["vertices"].dtype)} for p in vertices])
            if "assessment" in packed:
                _WORKER["assessment"] = packed["assessment"]
        except Exception as error:
            reason = getattr(error, "reason", None)
            if (phase == "input" and not isinstance(error, TimeoutError) and reason is None
                    and isinstance(error, (OSError, ValueError, TypeError, KeyError, IndexError,
                                           AttributeError, ArithmeticError, cut_connectors.UserError))):
                reason = {"stage": "world", "field": "final_witness", "value": str(error),
                          "bound": "complete exact emitted-world script"}
            _WORKER["initialization_error"] = {"error": str(error), "reason": reason, "timeout": isinstance(error, TimeoutError)}
        return
    _WORKER.update(spec=spec, bodies=unpack_bodies(packed), worlds={})


def _work_world(unverified: tuple) -> tuple:
    if unverified not in _WORKER["worlds"]:
        spec, bodies = _WORKER["spec"], _WORKER["bodies"]
        joints = joints_of(spec)
        groups = build_groups(bodies, links_of(spec, joints, set(unverified)), ground_of(spec, bodies))
        _WORKER["worlds"][unverified] = (joints, groups, {s.name: s for s in build_states(groups, joints)})
    return _WORKER["worlds"][unverified]


def _work_probe(job: tuple) -> tuple:
    unverified, state, gi = job
    joints, groups, states = _work_world(unverified)
    p = probe_group(groups[gi], groups, _WORKER["bodies"], joints, states[state], limits_of(_WORKER["spec"]))
    return (state, gi), portable(p)


def _work_sequence(job: tuple) -> tuple:
    unverified, engagements = job
    joints, groups, _ = _work_world(unverified)
    spec = _WORKER["spec"]
    return sequence.plan(_WORKER["bodies"], groups, joints, spec.get("frames") or {}, ground_of(spec, _WORKER["bodies"]), limits_of(spec), engagements, extra_links(spec))


def _work_engage(joint_id: str) -> dict:
    spec = _WORKER["spec"]
    joints = joints_of(spec)
    j = next(j for j in joints if j["id"] == joint_id)
    return catch.engage(j, _WORKER["bodies"], limits_of(spec), spec.get("fits"), joints, spec.get("materials"))


def engage_all(spec: dict, bodies: dict, joints: list[dict], limits: dict, pool=None) -> list[dict]:
    """Every compliant joint's engagement (COMPLIANCE 4.1), in the workers when there are some."""
    todo = [j for j in joints if compliant(j)]
    if pool is None:
        out = []
        for i, j in enumerate(todo):
            progress(f"measuring {j['id']}'s catch", i / max(1, len(todo)))
            out.append(catch.engage(j, bodies, limits, spec.get("fits"), joints, spec.get("materials")))
        return out
    return pool.map(_work_engage, [j["id"] for j in todo])


def make_pool(spec: dict, bodies: dict, jobs: int, *, force=False, preparation=None):
    import multiprocessing as mp
    import os

    n = int(os.environ.get("CLAY_MECHANICS_WORKERS", min(6, max(1, (os.cpu_count() or 2) - 2))))
    n = min(n, jobs)
    if n <= 1 and not force:
        return None
    n = max(1, n)
    ctx = mp.get_context("forkserver")
    ctx.set_forkserver_preload(["clay_py.mechanics"])
    packed = pack_bodies(bodies) if preparation is None else preparation
    return ctx.Pool(n, initializer=_work_init, initargs=(spec, packed))


def plan_async(pool, unverified: set[str], engagements: list[dict]):
    """Start the assembly sequence in a worker; `.get()` gives what `mechanics_sequence.plan` returns."""
    return pool.apply_async(_work_sequence, ((tuple(sorted(unverified)), engagements),))


def _work_cut_witness(job):
    import os
    from clay_py import cut_connectors

    try:
        if "initialization_error" in _WORKER:
            return _WORKER["initialization_error"]
        if isinstance(job, int):
            job = _WORKER["jobs"][job]
        result = cut_connectors.evaluate_world_stage(_WORKER["spec"], _WORKER["bodies"], job, _WORKER["spec"]["deadline"])
        return {"result": result, "pid": os.getpid()}
    except Exception as error:
        return {"error": str(error), "timeout": isinstance(error, TimeoutError)}


def _work_cut_prepared():
    if "initialization_error" in _WORKER:
        return _WORKER["initialization_error"]
    answer = {"evidence": _WORKER["evidence"], "stages": len(_WORKER["jobs"]), "transport": _WORKER["transport"]}
    if "assessment" in _WORKER:
        from clay_py import cut_connectors

        answer["assessment"] = cut_connectors.assess_final_bodies(
            _WORKER["spec"], _WORKER["bodies"], _WORKER["assessment"], _WORKER["spec"]["deadline"])
    return answer


def _cut_answer(task, deadline):
    import multiprocessing
    import time
    from clay_py import cut_connectors

    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise TimeoutError("fixed witness deadline exhausted")
    try:
        answer = task.get(timeout=remaining)
    except multiprocessing.TimeoutError as error:
        raise TimeoutError("fixed witness worker deadline exhausted") from error
    except Exception as error:
        raise RuntimeError("fixed witness worker transport failed: " + str(error)) from error
    if "error" in answer:
        if answer.get("reason"):
            raise cut_connectors._ProfileUnavailable(**answer["reason"])
        if answer.get("timeout"):
            raise TimeoutError(answer["error"])
        raise RuntimeError("fixed witness worker failed: " + answer["error"])
    return answer


def _prepare_cut_witness(preparation, deadline, checkpoint=None):
    import time

    if time.monotonic() >= deadline:
        raise TimeoutError("fixed witness deadline exhausted")
    upper_stages = (preparation["hosts"] + 9 * preparation["keys"]) * len(preparation["snapshot"]["source"]["copies"])
    workers = make_pool({"deadline": deadline}, None, upper_stages, force=True, preparation=preparation)
    prepared = None
    pending = []
    indices, completed = {}, {}
    try:
        prepared = _cut_answer(workers.apply_async(_work_cut_prepared), deadline)
        prepared.update(checks=[], workers=workers._processes, worker_pids=[],
                        start_method=workers._ctx.get_start_method(), initializer=workers._initializer.__name__)
        if checkpoint is not None:
            checkpoint({"prepared": prepared})
        pending = [workers.apply_async(_work_cut_witness, (i,)) for i in range(prepared["stages"])]
        indices = {task: i for i, task in enumerate(pending)}
        while pending:
            if time.monotonic() >= deadline:
                raise TimeoutError("fixed witness worker deadline exhausted")
            ready = [task for task in pending if task.ready()]
            if not ready:
                pending[0].wait(timeout=min(.01, max(0, deadline - time.monotonic())))
            for task in ready:
                answer = _cut_answer(task, deadline)
                completed[indices[task]] = answer["result"]
                prepared["checks"] = [completed[i] for i in sorted(completed)]
                prepared["worker_pids"] = sorted(set(prepared["worker_pids"]) | {answer["pid"]})
                pending.remove(task)
                if checkpoint is not None:
                    checkpoint({"completed": answer, "index": indices[task]})
        workers.close()
        for child in list(workers._pool):
            child.join(timeout=max(0, deadline - time.monotonic()))
            if child.exitcode is None:
                raise TimeoutError("fixed witness initialization/shutdown deadline exhausted")
        workers.join()
        return prepared
    except BaseException as error:
        workers.terminate()
        workers.join()
        if prepared is not None and isinstance(error, Exception):
            for task in pending:
                if task.ready():
                    try:
                        answer = task.get(timeout=0)
                    except Exception:
                        continue
                    if "result" in answer:
                        completed[indices[task]] = answer["result"]
                        prepared["worker_pids"] = sorted(set(prepared["worker_pids"]) | {answer["pid"]})
            prepared["checks"] = [completed[i] for i in sorted(completed)]
            prepared["failure"] = {"error": str(error), "timeout": isinstance(error, TimeoutError)}
            return prepared
        raise


def _cut_prepare_main(lifetime_guard_pid=None):
    import json
    import signal
    import sys
    from clay_py import cut_connectors

    def cancelled(*_):
        raise TimeoutError("fixed witness launch deadline exhausted")

    signal.signal(signal.SIGTERM, cancelled)

    def checkpoint(record):
        if "prepared" in record:
            record["prepared"]["lifetime_guard_pid"] = lifetime_guard_pid
        sys.stdout.write(json.dumps(record, allow_nan=False) + "\n")
        sys.stdout.flush()

    try:
        request = json.load(sys.stdin)
        answer = {"prepared": _prepare_cut_witness(request["preparation"], request["deadline"], checkpoint)}
        answer["prepared"]["lifetime_guard_pid"] = lifetime_guard_pid
    except cut_connectors._ProfileUnavailable as error:
        answer = {"reason": error.reason}
    except Exception as error:
        answer = {"error": str(error), "timeout": isinstance(error, TimeoutError)}
    sys.stdout.write(json.dumps(answer, allow_nan=False))


_CUT_BOOTSTRAP = """
import os, signal
reader = {reader}
os.set_inheritable(reader, False)
previous_term = signal.signal(signal.SIGTERM, signal.SIG_IGN)
guard = os.fork()
if guard == 0:
    # This child only watches the kernel pipe. It never imports native geometry.
    for fd in (0, 1, 2):
        if fd != reader:
            os.close(fd)
    try:
        while os.read(reader, 1):
            pass
    finally:
        try:
            os.killpg(os.getpgrp(), signal.SIGKILL)
        finally:
            os._exit(0)
signal.signal(signal.SIGTERM, previous_term)
os.close(reader)
def compute():
    from clay_py.mechanics_pool import _cut_prepare_main
    _cut_prepare_main(guard)
compute()
# Keep the guard through interpreter shutdown. The caller stops the whole session.
"""


def prepare_cut_witness(development, context, outputs, out_dir, deadline):
    """Cancel exact preparation and even a cold forkserver launch with the request."""
    import json
    import os
    import signal
    import subprocess
    import sys
    import time
    from clay_py import cut_connectors

    if time.monotonic() >= deadline:
        raise TimeoutError("fixed witness deadline exhausted")
    preparation = {"data": development.data, "hosts": len(development.hosts), "keys": len(development.connectors),
                   "snapshot": context.snapshot, "body_ids": list(context.bodies), "outputs": outputs, "out_dir": str(out_dir)}
    if getattr(development, "assessment", None) is not None:
        preparation["assessment"] = development.assessment
    request = cut_connectors.encode_cut_request({"preparation": preparation, "deadline": deadline}, deadline)
    if time.monotonic() >= deadline:
        raise TimeoutError("fixed witness transport deadline exhausted")
    reader, lifetime = os.pipe()
    try:
        process = subprocess.Popen([sys.executable, "-c", _CUT_BOOTSTRAP.format(reader=reader)],
                                   stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                   start_new_session=True, pass_fds=(reader,))
    except BaseException as error:
        os.close(reader)
        os.close(lifetime)
        if isinstance(error, OSError):
            raise RuntimeError("fixed witness launch failed: " + str(error)) from error
        raise
    os.close(reader)

    def stop(sig):
        try:
            os.killpg(process.pid, sig)
        except ProcessLookupError:
            pass
        except PermissionError as error:
            # Darwin can return EPERM after only zombies remain in the group.
            if sys.platform != "darwin":
                raise RuntimeError("fixed witness cleanup failed: " + str(error)) from error

    launch_timeout = False
    try:
        try:
            stdout, stderr = process.communicate(request, timeout=max(0, deadline - time.monotonic()))
        except subprocess.TimeoutExpired as error:
            stop(signal.SIGTERM)
            try:
                stdout, stderr = process.communicate(timeout=.1)
            except subprocess.TimeoutExpired:
                stop(signal.SIGKILL)
                stdout, stderr = process.communicate()
            launch_timeout = True
        except (OSError, ValueError) as error:
            raise RuntimeError("fixed witness launch transport failed: " + str(error)) from error
        answer, response_error, completed_checks = {}, None, {}
        for line in stdout.splitlines():
            try:
                record = json.loads(line)
                if not isinstance(record, dict):
                    raise ValueError("no preparation result")
                if "prepared" in record:
                    answer = record
                    completed_checks = {}
                elif "completed" in record and isinstance(answer.get("prepared"), dict):
                    completed = record["completed"]
                    completed_checks[record["index"]] = completed["result"]
                    answer["prepared"]["checks"] = [completed_checks[i] for i in sorted(completed_checks)]
                    answer["prepared"]["worker_pids"] = sorted(set(answer["prepared"]["worker_pids"]) | {completed["pid"]})
                elif "error" in record or "reason" in record:
                    if isinstance(answer.get("prepared"), dict):
                        answer["prepared"]["failure"] = {"error": record.get("error", str(record.get("reason"))),
                                                           "timeout": record.get("timeout", False)}
                    else:
                        answer = record
                else:
                    raise ValueError("unknown preparation record")
            except (ValueError, TypeError, KeyError, AttributeError) as error:
                response_error = "fixed witness launch returned invalid JSON: " + str(error)
                break
        if process.returncode:
            response_error = "fixed witness launch failed: " + stderr
        if response_error is not None:
            if not isinstance(answer.get("prepared"), dict):
                if launch_timeout:
                    raise TimeoutError("fixed witness preparation/launch deadline exhausted")
                raise RuntimeError(response_error)
            answer["prepared"]["failure"] = {"error": response_error, "timeout": False}
        if launch_timeout:
            if not isinstance(answer, dict) or not isinstance(answer.get("prepared"), dict):
                raise TimeoutError("fixed witness preparation/launch deadline exhausted")
            answer["prepared"]["failure"] = {"error": "fixed witness preparation/launch deadline exhausted", "timeout": True}
        if not isinstance(answer, dict):
            raise RuntimeError("fixed witness launch returned no preparation result")
        if "reason" in answer:
            raise cut_connectors._ProfileUnavailable(**answer["reason"])
        if "error" in answer:
            if answer["timeout"]:
                raise TimeoutError(answer["error"])
            raise RuntimeError("fixed witness preparation failed: " + answer["error"])
        if not isinstance(answer.get("prepared"), dict):
            raise RuntimeError("fixed witness launch returned no preparation result")
        return {**answer["prepared"], "launcher_pid": process.pid}
    finally:
        # The session contains only this request, including its forkserver/tracker.
        try:
            stop(signal.SIGKILL)
            process.communicate()
        finally:
            os.close(lifetime)


def cut_witness(spec, bodies, jobs, deadline):
    """Run the prescribed stages, without asking the general planner for an order."""
    import multiprocessing
    import time
    try:
        workers = make_pool({**spec, "deadline": deadline}, bodies, len(jobs), force=True)
    except Exception as error:
        raise RuntimeError("fixed witness worker initialization failed: " + str(error)) from error
    try:
        pending = [workers.apply_async(_work_cut_witness, (job,)) for job in jobs]
        checks, pids = [], set()
        for task in pending:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError("fixed witness deadline exhausted")
            try:
                answer = task.get(timeout=remaining)
            except multiprocessing.TimeoutError as error:
                raise TimeoutError("fixed witness worker deadline exhausted") from error
            except Exception as error:
                raise RuntimeError("fixed witness worker transport failed: " + str(error)) from error
            if "error" in answer:
                if answer["timeout"]:
                    raise TimeoutError(answer["error"])
                raise RuntimeError("fixed witness worker failed: " + answer["error"])
            checks.append(answer["result"])
            pids.add(answer["pid"])
        count = workers._processes
        workers.close()
        workers.join()
        return checks, count, sorted(pids)
    except BaseException:
        workers.terminate()
        workers.join()
        raise
