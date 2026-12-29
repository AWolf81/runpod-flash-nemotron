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


async def test_pod_heartbeat(app: web.Application) -> None:
    """Experiment for RunPod's Hub/build tests (2026-12-30).

    In the test pod, RunPod's aiapi mock runs in the same container
    (HOST_ACCESS_TOKEN=test) and never counted our worker (workersRunning=0),
    although it was listening and ready. Queue workers announce themselves by
    calling RUNPOD_WEBHOOK_PING (the RunPod SDK's heartbeat); load-balanced
    workers have no SDK. This sends the same heartbeat, only in the test pod.
    """
    if os.environ.get("HOST_ACCESS_TOKEN") != "test":
        return
    ping = os.environ.get("RUNPOD_WEBHOOK_PING", "")
    if not ping:
        print("handler: test pod detected, but RUNPOD_WEBHOOK_PING is not set", flush=True)
        return
    pod_id = os.environ.get("RUNPOD_POD_ID", "local")
    url = ping.replace("$RUNPOD_POD_ID", pod_id).replace("$RUNPOD_ENDPOINT_ID", os.environ.get("RUNPOD_ENDPOINT_ID", ""))
    headers = {}
    if os.environ.get("RUNPOD_AI_API_KEY"):
        headers["Authorization"] = os.environ["RUNPOD_AI_API_KEY"]
    session: ClientSession = app["session"]
    logged = 0
    while True:
        try:
            async with session.get(
                url, headers=headers, params={"runpod_version": "lb-heartbeat"},
                timeout=ClientTimeout(total=5),
            ) as r:
                if logged < 3:
                    print(f"handler: test-pod heartbeat -> HTTP {r.status}", flush=True)
                    logged += 1
        except Exception as e:
            if logged < 3:
                print(f"handler: test-pod heartbeat failed: {e}", flush=True)
                logged += 1
        await asyncio.sleep(5)


async def on_startup(app: web.Application) -> None:
    app["session"] = ClientSession(auto_decompress=False)
    _log_env_names()
    app["heartbeat"] = asyncio.create_task(test_pod_heartbeat(app))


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
