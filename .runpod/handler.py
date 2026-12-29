"""Front door on $PORT for RunPod load-balanced workers and pods.

Named handler.py and kept in .runpod/ because the RunPod Hub expects a
handler.py there (or in the repo root). It lives in .runpod/ so the Flash
build, which packages the repo root, does not pick it up. The Dockerfile
copies it into the image; docker/start.sh runs it.

- GET /ping  : 200 when llama-server is ready, 204 while the model downloads
               or loads (RunPod LB treats 204 as "initializing"; any other
               code would mark the worker unhealthy).
- GET /health: JSON with the current startup step (503 until ready) and the
               volume state ("volume": "seeding" while this worker still
               copies the model to the volume for later workers).
- everything else is streamed through to llama-server on 127.0.0.1:$LLAMA_PORT
  (SSE streaming included). While the model is not ready, API calls get a
  503 with a readable status instead of a connection error.

Status text written by start.sh to $STATUS_FILE is shown in /ping and 503s.
"""

import asyncio
import json
import os

from aiohttp import ClientSession, ClientTimeout, web

PORT = int(os.environ.get("PORT", "80"))
LLAMA_PORT = int(os.environ.get("LLAMA_PORT", "8081"))
STATUS_FILE = os.environ.get("STATUS_FILE", "/tmp/nemotron-status")
VOLUME_STATUS_FILE = os.environ.get("VOLUME_STATUS_FILE", "/tmp/nemotron-volume-status")
UPSTREAM = f"http://127.0.0.1:{LLAMA_PORT}"

HOP_BY_HOP = {
    "connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
    "te", "trailers", "transfer-encoding", "upgrade", "host", "content-length",
}


def _read(path: str, default: str) -> str:
    try:
        with open(path) as f:
            return f.read().strip() or default
    except OSError:
        return default


def status_text() -> str:
    return _read(STATUS_FILE, "starting")


def volume_text() -> str:
    """none | seeding | seeded | ready | seed failed — see docker/start.sh.
    "seeding" means this worker is still copying the model to the volume:
    stopping it now makes the next worker download again."""
    return _read(VOLUME_STATUS_FILE, "unknown")


async def llama_ready(session: ClientSession) -> bool:
    try:
        async with session.get(f"{UPSTREAM}/health", timeout=ClientTimeout(total=2)) as r:
            return r.status == 200
    except Exception:
        return False


async def ping(request: web.Request) -> web.Response:
    if await llama_ready(request.app["session"]):
        return web.json_response({"status": "ready"})
    # 204 must not carry a body.
    return web.Response(status=204, headers={"X-Nemotron-Status": status_text()})


async def health(request: web.Request) -> web.Response:
    ready = await llama_ready(request.app["session"])
    return web.json_response(
        {"status": "ready" if ready else status_text(), "volume": volume_text()},
        status=200 if ready else 503,
    )


async def proxy(request: web.Request) -> web.StreamResponse:
    session: ClientSession = request.app["session"]
    if not await llama_ready(session):
        return web.json_response(
            {"error": {"message": f"model not ready: {status_text()}", "type": "unavailable"}},
            status=503,
        )

    headers = {k: v for k, v in request.headers.items() if k.lower() not in HOP_BY_HOP}
    # RunPod's gateway authenticates with the RunPod API key. Only forward the
    # client's Authorization header when llama-server has its own key set
    # (pod deployments); otherwise llama-server needs none.
    if not os.environ.get("LLAMA_API_KEY"):
        headers.pop("Authorization", None)
        headers.pop("authorization", None)

    body = await request.read()
    try:
        async with session.request(
            request.method,
            f"{UPSTREAM}{request.rel_url}",
            headers=headers,
            data=body if body else None,
            timeout=ClientTimeout(total=None, sock_read=1800),
        ) as upstream:
            resp = web.StreamResponse(
                status=upstream.status,
                headers={k: v for k, v in upstream.headers.items() if k.lower() not in HOP_BY_HOP},
            )
            await resp.prepare(request)
            async for chunk in upstream.content.iter_any():
                await resp.write(chunk)
            await resp.write_eof()
            return resp
    except (ConnectionResetError, asyncio.CancelledError):
        raise
    except Exception as e:
        return web.json_response({"error": {"message": f"proxy error: {e}", "type": "proxy"}}, status=502)


def _log_env_names() -> None:
    """Log the names (never values) of RunPod-related env vars, to see what a
    given environment (endpoint, pod, Hub/build test pod) provides."""
    names = sorted(
        k for k in os.environ
        if k.startswith(("RUNPOD_", "RP_", "PORT", "HEALTH", "HOST_ACCESS"))
    )
    print(f"handler: env names: {' '.join(names) or '(none)'}", flush=True)


def _test_log(msg: str, _count: dict = {}) -> None:
    """Rate-limited log for the test-pod bridge (first 5 per message kind)."""
    key = msg.split(":")[0]
    _count[key] = _count.get(key, 0) + 1
    if _count[key] <= 5:
        print(f"handler: test-pod {msg}", flush=True)


async def test_pod_job_bridge(app: web.Application) -> None:
    """Make RunPod's Hub/build tests work for this load-balanced worker.

    Found 2026-12-30: the test pod runs RunPod's aiapi mock in the same
    container (HOST_ACCESS_TOKEN=test) and provides the *queue-worker*
    webhooks RUNPOD_WEBHOOK_GET_JOB / RUNPOD_WEBHOOK_POST_OUTPUT (no
    RUNPOD_WEBHOOK_PING). It queues each tests.json case as a job and only
    counts a worker that takes jobs (workersRunning stayed 0 although we were
    listening and ready). So, in the test pod only, act like a queue worker:
    take a job, replay its {method, path, body} against our own server, and
    post the result. Real endpoints don't set HOST_ACCESS_TOKEN=test.
    """
    if os.environ.get("HOST_ACCESS_TOKEN") != "test":
        return
    get_job = os.environ.get("RUNPOD_WEBHOOK_GET_JOB", "")
    post_output = os.environ.get("RUNPOD_WEBHOOK_POST_OUTPUT", "")
    if not get_job or not post_output:
        _test_log("bridge: queue webhooks not set, nothing to do")
        return

    pod_id = os.environ.get("RUNPOD_POD_ID", "local")
    key = os.environ.get("RUNPOD_AI_API_KEY") or os.environ.get("RUNPOD_API_KEY") or ""
    headers = {"Authorization": key} if key else {}
    get_url = get_job.replace("$RUNPOD_POD_ID", pod_id).replace("$ID", pod_id)
    done_tpl = post_output.replace("$RUNPOD_POD_ID", pod_id)
    session: ClientSession = app["session"]
    own = f"http://127.0.0.1:{PORT}"
    tests = os.environ.get("RUNPOD_TESTS", "")
    _test_log(f"bridge: started (RUNPOD_TESTS {len(tests)} chars: {tests[:300]!r})")

    # Take jobs only once the model is ready, so test timeouts measure the API.
    while not await llama_ready(session):
        await asyncio.sleep(2)
    _test_log("bridge: model ready, polling for jobs")

    while True:
        try:
            async with session.get(get_url, headers=headers, params={"job_in_progress": "0"},
                                   timeout=ClientTimeout(total=30)) as r:
                raw = await r.read()
                _test_log(f"get-job: HTTP {r.status}, {len(raw)} bytes")
                if r.status != 200 or not raw.strip():
                    await asyncio.sleep(1)
                    continue
                job = json.loads(raw)
        except Exception as e:
            _test_log(f"get-job failed: {e!r}")
            await asyncio.sleep(2)
            continue

        if isinstance(job, list):          # batch form
            job = job[0] if job else {}
        job_id = str(job.get("id", ""))
        inp = job.get("input") or {}
        _test_log(f"job: {job_id} input keys {sorted(inp) if isinstance(inp, dict) else type(inp).__name__}")

        result: dict
        try:
            method = str(inp.get("method", "GET")).upper()
            path = str(inp.get("path", "/"))
            body = inp.get("body")
            want = int(inp.get("status", 200))
            async with session.request(method, own + path, json=body if body is not None else None,
                                       timeout=ClientTimeout(total=600)) as up:
                text = await up.text()
                try:
                    payload = json.loads(text)
                except Exception:
                    payload = text
                if up.status == want:
                    result = {"output": payload}
                else:
                    result = {"error": f"{method} {path}: HTTP {up.status}, expected {want}: {text[:500]}"}
                _test_log(f"job-result: {method} {path} -> HTTP {up.status} (expected {want})")
        except Exception as e:
            result = {"error": f"bridge error: {e!r}"}

        done_url = done_tpl.replace("$ID", job_id)
        try:
            async with session.post(done_url, headers={**headers, "Content-Type": "application/json"},
                                    data=json.dumps(result), timeout=ClientTimeout(total=30)) as r:
                _test_log(f"post-output: HTTP {r.status}")
        except Exception as e:
            _test_log(f"post-output failed: {e!r}")


async def on_startup(app: web.Application) -> None:
    app["session"] = ClientSession(auto_decompress=False)
    _log_env_names()
    app["heartbeat"] = asyncio.create_task(test_pod_job_bridge(app))


async def on_cleanup(app: web.Application) -> None:
    app["heartbeat"].cancel()
    await app["session"].close()


def main() -> None:
    app = web.Application(client_max_size=64 * 1024 * 1024)
    app.on_startup.append(on_startup)
    app.on_cleanup.append(on_cleanup)
    app.router.add_get("/ping", ping)
    app.router.add_get("/health", health)
    app.router.add_route("*", "/{tail:.*}", proxy)

    # Listen on PORT, PORT_HEALTH and EXTRA_PORTS. In RunPod's build/Hub test
    # pod, RunPod's own load-balancer mock (aiapi) runs in the same container
    # and already holds port 80 (2026-12-29: "bind on ('0.0.0.0', 80): address
    # already in use" killed the handler, so tests never saw a worker).
    # Ports that are taken are skipped; only if none can be bound do we fail.
    ports = {PORT, int(os.environ.get("PORT_HEALTH", PORT))}
    for p in os.environ.get("EXTRA_PORTS", "8000").replace(",", " ").split():
        if p.isdigit() and int(p) != LLAMA_PORT:
            ports.add(int(p))

    async def serve() -> None:
        runner = web.AppRunner(app, access_log=None)
        await runner.setup()
        bound = []
        for p in sorted(ports):
            try:
                await web.TCPSite(runner, "0.0.0.0", p).start()
                bound.append(p)
            except OSError as e:
                print(f"handler: port {p} not available ({e.strerror}), skipping", flush=True)
        if not bound:
            raise SystemExit(f"handler: could not bind any of the ports {sorted(ports)}")
        print(f"handler listening on ports {bound}", flush=True)
        await asyncio.Event().wait()

    asyncio.run(serve())


if __name__ == "__main__":
    main()
