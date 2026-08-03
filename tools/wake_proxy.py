"""
Wake-on-demand reverse proxy for the dual-EPYC inference node.

WHY THIS EXISTS
---------------
powerctl now powers the EPYC node off after 10 idle minutes. Every *scripted* consumer
was taught to call Ensure-NodeUp.ps1 first, but OpenClaw is not scripted -- it is a plain
OpenAI-compatible HTTP client pointed at the node. When the node is asleep those requests
just fail with a connection error and nothing wakes anything, so the "universal wake"
promise had a hole exactly where the human sits.

This proxy plugs it. Point OpenClaw at http://127.0.0.1:8081/v1 instead of the node, and:

  * node up    -> transparent pass-through, negligible overhead
  * node down  -> kick off Ensure-NodeUp in the background and return a 503 that SAYS SO,
                  with an ETA, instead of hanging or erroring opaquely

DESIGN NOTE: why 503-and-retry rather than blocking until ready.
A cold wake is ~6 min to a serviceable inference server. No sane HTTP client waits that
long -- OpenClaw would time out mid-wake and the user would see a generic failure while
the node quietly finished booting. Failing fast with an honest message keeps the user
informed, and because the wake proceeds in the background their next attempt succeeds.

Stdlib only, by design: this runs on J_DESKTOP beside OpenClaw and should not need a
package install to keep working.
"""
from __future__ import annotations

import http.client
import json
import os
import socket
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

NODE_HOST = os.environ.get("EPYC_NODE_HOST", "10.55.0.3")
NODE_PORT = int(os.environ.get("EPYC_NODE_PORT", "8080"))
LISTEN_HOST = os.environ.get("WAKE_PROXY_HOST", "127.0.0.1")
LISTEN_PORT = int(os.environ.get("WAKE_PROXY_PORT", "8081"))

ENSURE_UP = r"C:\AI_projects\_tools\powerctl\tools\Ensure-NodeUp.ps1"
NODE_NAME = "epyc-dual-7f52"

# Measured 2026-08-03 on a real cold power-off: OS serviceable at 2m57s, llama-server
# answering 200 at 5m47s. Quote the number that matters to a caller: inference-ready.
COLD_WAKE_SECONDS = 6 * 60

# Upstream can take a long time per token on a 120B running on CPU. Generous, but finite.
UPSTREAM_TIMEOUT = 900

_wake_lock = threading.Lock()
_wake_thread: threading.Thread | None = None
_wake_started_at: float = 0.0


def log(msg: str) -> None:
    print(f"[{time.strftime('%H:%M:%S')}] {msg}", flush=True)


def node_is_up(timeout: float = 1.5) -> bool:
    """TCP reachability of the inference port. Never ping -- ICMP is firewalled on these nodes."""
    try:
        with socket.create_connection((NODE_HOST, NODE_PORT), timeout=timeout):
            return True
    except OSError:
        return False


def _run_wake() -> None:
    global _wake_started_at
    log(f"node down -- invoking Ensure-NodeUp (expect ~{COLD_WAKE_SECONDS // 60} min)")
    try:
        proc = subprocess.run(
            [
                "powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass",
                "-File", ENSURE_UP,
                "-Node", NODE_NAME,
                "-RequirePort", str(NODE_PORT),
                "-TimeoutMinutes", "12",
            ],
            capture_output=True, text=True, timeout=15 * 60,
        )
        if proc.returncode == 0:
            log("wake complete -- node is serving")
        else:
            log(f"wake FAILED rc={proc.returncode}: {(proc.stderr or proc.stdout or '').strip()[:400]}")
    except Exception as exc:  # noqa: BLE001 - a dead wake thread must not kill the proxy
        log(f"wake raised: {exc}")
    finally:
        _wake_started_at = 0.0


def ensure_waking() -> int:
    """Start a wake if one is not already running. Returns seconds elapsed in the current wake.

    Guarded so a burst of requests against a sleeping node triggers exactly one wake rather
    than one BMC power-on per request.
    """
    global _wake_thread, _wake_started_at
    with _wake_lock:
        if _wake_thread is not None and _wake_thread.is_alive():
            return int(time.time() - _wake_started_at)
        _wake_started_at = time.time()
        _wake_thread = threading.Thread(target=_run_wake, name="wake", daemon=True)
        _wake_thread.start()
        return 0


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "epyc-wake-proxy"

    def log_message(self, fmt: str, *args) -> None:  # quieter default logging
        pass

    def handle_one_request(self) -> None:
        # Clients that close a keep-alive connection rather than reusing it make socketserver
        # dump a full ConnectionResetError traceback. It is routine, not a fault, and it buries
        # the lines that matter in this log.
        try:
            super().handle_one_request()
        except (ConnectionResetError, ConnectionAbortedError):
            self.close_connection = True

    # --- helpers ---------------------------------------------------------
    def _send_json(self, code: int, payload: dict, extra_headers: dict | None = None) -> None:
        body = json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        for k, v in (extra_headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def _waking_response(self, elapsed: int) -> None:
        remaining = max(COLD_WAKE_SECONDS - elapsed, 30)
        self._send_json(
            503,
            {
                "error": {
                    "message": (
                        f"EPYC node is powered down and is being woken now "
                        f"(~{remaining // 60}m{remaining % 60:02d}s remaining). "
                        f"Retry shortly -- the wake continues in the background."
                    ),
                    "type": "node_waking",
                    "code": "node_waking",
                    "elapsed_seconds": elapsed,
                    "eta_seconds": remaining,
                }
            },
            extra_headers={"Retry-After": str(min(remaining, 120))},
        )

    # --- proxying --------------------------------------------------------
    def _proxy(self) -> None:
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else None

        if not node_is_up():
            elapsed = ensure_waking()
            log(f"{self.command} {self.path} -> 503 node_waking (elapsed {elapsed}s)")
            self._waking_response(elapsed)
            return

        headers = {
            k: v for k, v in self.headers.items()
            if k.lower() not in ("host", "content-length", "connection", "accept-encoding")
        }
        if body is not None:
            headers["Content-Length"] = str(len(body))
        # Identity encoding keeps SSE chunks intact for streaming completions.
        headers["Accept-Encoding"] = "identity"

        try:
            conn = http.client.HTTPConnection(NODE_HOST, NODE_PORT, timeout=UPSTREAM_TIMEOUT)
            conn.request(self.command, self.path, body=body, headers=headers)
            resp = conn.getresponse()
        except Exception as exc:  # noqa: BLE001
            # It answered the reachability probe but failed the real request -- most often
            # llama-server is up but still loading the model (it 503s), or it went down
            # between the probe and now.
            log(f"{self.command} {self.path} -> upstream error: {exc}")
            self._send_json(502, {"error": {"message": f"upstream error: {exc}", "type": "upstream_error"}})
            return

        if resp.status == 503:
            # The node is powered on and listening, but llama-server has not finished pulling
            # the 59 GiB model off disk yet -- it binds the port early and 503s until loaded.
            # This is a DIFFERENT state from "node asleep" and must not trigger another wake:
            # Ensure-NodeUp judges readiness on TCP alone and would return "already ready"
            # instantly, so a wake here would spin uselessly on every request.
            resp.read()
            conn.close()
            log(f"{self.command} {self.path} -> 503 model_loading")
            self._send_json(
                503,
                {
                    "error": {
                        "message": (
                            "EPYC node is awake but llama-server is still loading the model "
                            "(~3 min from boot). Retry shortly."
                        ),
                        "type": "model_loading",
                        "code": "model_loading",
                    }
                },
                extra_headers={"Retry-After": "30"},
            )
            return

        self.send_response(resp.status)
        hop_by_hop = {"connection", "transfer-encoding", "keep-alive", "content-length"}
        for k, v in resp.getheaders():
            if k.lower() not in hop_by_hop:
                self.send_header(k, v)
        # Stream rather than buffer: a buffered proxy would defeat token-by-token output.
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()

        try:
            while True:
                chunk = resp.read(1024)
                if not chunk:
                    break
                self.wfile.write(b"%X\r\n%s\r\n" % (len(chunk), chunk))
                self.wfile.flush()
            self.wfile.write(b"0\r\n\r\n")
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            log(f"{self.command} {self.path} -> client disconnected mid-stream")
        finally:
            conn.close()

    def do_GET(self) -> None:  # noqa: N802
        # Local liveness check that never touches the node, so you can tell "proxy is dead"
        # apart from "node is asleep".
        if self.path == "/_proxy/health":
            self._send_json(200, {"proxy": "ok", "node_up": node_is_up(), "node": f"{NODE_HOST}:{NODE_PORT}"})
            return
        self._proxy()

    def do_POST(self) -> None:  # noqa: N802
        self._proxy()

    def do_DELETE(self) -> None:  # noqa: N802
        self._proxy()


def main() -> int:
    srv = ThreadingHTTPServer((LISTEN_HOST, LISTEN_PORT), Handler)
    srv.daemon_threads = True
    log(f"wake-proxy listening on http://{LISTEN_HOST}:{LISTEN_PORT} -> {NODE_HOST}:{NODE_PORT}")
    log(f"point OpenClaw at http://{LISTEN_HOST}:{LISTEN_PORT}/v1")
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        log("shutting down")
    return 0


if __name__ == "__main__":
    sys.exit(main())
