#!/usr/bin/env python3
"""Standalone test for franky_ui_rpc — no franky bridge needed.

This script mocks the UDS bridge so you can test the Python runtime
and your handlers without running franky.

Usage:
    python3 test_sandbox_rpc.py

It creates a temporary UDS socket, starts a mock bridge thread that:
  1. Accepts the service_ready frame
  2. Sends an rpc_call frame
  3. Reads the rpc_result frame and prints it

Then it starts your service script in a subprocess with the right env vars.
"""
import json
import os
import socket
import sys
import tempfile
import threading
import subprocess
import time

# --- The service script (your handlers go here) ---
SERVICE_SCRIPT = '''
import franky_ui_rpc as rpc

@rpc.handler
def echo(args):
    text = args.get("text", "")
    return {"echoed": text, "length": len(text), "received_keys": sorted(args.keys())}

@rpc.handler
def ping(args):
    return {"pong": True, "args": args}

rpc.serve()
'''

def mock_bridge(sock_path, token, ready_event):
    """Mock bridge: accept service_ready, send rpc_call, read rpc_result."""
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    if os.path.exists(sock_path):
        os.unlink(sock_path)
    srv.bind(sock_path)
    srv.listen(1)
    ready_event.set()

    conn, addr = srv.accept()
    print(f"[bridge] service connected")

    # Read service_ready frame.
    data = b""
    while b"\n" not in data:
        chunk = conn.recv(65536)
        if not chunk:
            print("[bridge] service disconnected before ready")
            return
        data += chunk
    line = data.decode("utf-8").strip()
    print(f"[bridge] service_ready: {line}")
    req = json.loads(line)

    # Verify token.
    if req.get("token") != token:
        print(f"[bridge] BAD TOKEN: {req.get('token')}")
        conn.close()
        return
    print(f"[bridge] service={req.get('service')} handlers={req.get('handlers')}")

    # Send ack.
    conn.sendall(b'{"ok":true}\n')
    print("[bridge] sent ack")

    # Wait for READY line on stdout (handled by the subprocess, not here).

    # Send an rpc_call frame (tab-separated format).
    time.sleep(0.5)  # give the service time to start the loop
    call_id = "test-call-1"
    rpc_call_frame = call_id + "\t" + json.dumps({
        "op": "rpc_call",
        "service": "test-service",
        "handler": "echo",
        "arguments": {"text": "hello from mock bridge"},
    })
    conn.sendall((rpc_call_frame + "\n").encode("utf-8"))
    print(f"[bridge] sent rpc_call: {rpc_call_frame[:80]}...")

    # Read rpc_result frame (tab-separated).
    data = b""
    while b"\n" not in data:
        chunk = conn.recv(65536)
        if not chunk:
            print("[bridge] service disconnected before result")
            return
        data += chunk
    result_line = data.decode("utf-8").strip()
    print(f"[bridge] rpc_result: {result_line}")

    # Parse the result.
    tab_idx = result_line.find("\t")
    if tab_idx >= 0:
        result_call_id = result_line[:tab_idx]
        result_body = result_line[tab_idx + 1:]
        print(f"[bridge] call_id={result_call_id}")
        print(f"[bridge] result_json={result_body}")
        try:
            result = json.loads(result_body)
            print(f"[bridge] PARSED RESULT: {json.dumps(result, indent=2)}")
        except Exception as e:
            print(f"[bridge] result parse error: {e}")
    else:
        print(f"[bridge] NO TAB in result: {result_line}")

    # Send a second call to test ping.
    call_id2 = "test-call-2"
    rpc_call2 = call_id2 + "\t" + json.dumps({
        "op": "rpc_call",
        "service": "test-service",
        "handler": "ping",
        "arguments": {"any": "thing"},
    })
    conn.sendall((rpc_call2 + "\n").encode("utf-8"))
    print(f"[bridge] sent rpc_call 2 (ping)")

    data2 = b""
    while b"\n" not in data2:
        chunk = conn.recv(65536)
        if not chunk:
            print("[bridge] service disconnected before result 2")
            return
        data2 += chunk
    result2 = data2.decode("utf-8").strip()
    print(f"[bridge] ping_result: {result2}")

    conn.close()
    print("[bridge] done")


def main():
    # Create a temp dir for the UDS socket + SDK.
    tmpdir = tempfile.mkdtemp(prefix="franky-test-")
    sock_path = os.path.join(tmpdir, "test.sock")
    token = "a" * 64  # 32 bytes hex = 64 chars

    # Write the SDK files.
    sdk_dir = os.path.join(tmpdir, "mcp_sdk")
    os.makedirs(sdk_dir)

    # Get the ui_runtime_py content from the Zig source.
    # For standalone testing, just write a minimal version.
    ui_runtime = '''
"""franky sandbox RPC runtime — standalone test version."""
import json
import os
import socket
import sys
import traceback

_handlers = {}
_sock = None

def handler(fn):
    """Register a Python function as an RPC handler."""
    _handlers[fn.__name__] = fn
    return fn

def _read_line(sock):
    """Read one newline-terminated line from sock."""
    buf = b""
    while not buf.endswith(b"\\n"):
        chunk = sock.recv(65536)
        if not chunk:
            return None
        buf += chunk
    return buf.decode("utf-8").strip()

def _write_line(sock, text):
    """Write one line (text + newline) to sock."""
    sock.sendall((text + "\\n").encode("utf-8"))

def serve():
    """Connect to the UDS bridge, register handlers, and loop on rpc_call."""
    global _sock
    path = os.environ["FRANKY_MCP_SOCKET"]
    token = os.environ["FRANKY_MCP_TOKEN"]
    service_id = os.environ.get("FRANKY_SERVICE_ID", "default")
    handler_names = sorted(_handlers.keys())

    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.connect(path)
    _sock = sock

    # Register with the bridge.
    ready_frame = json.dumps({
        "op": "service_ready",
        "token": token,
        "service": service_id,
        "handlers": handler_names,
    })
    _write_line(sock, ready_frame)

    # Wait for the bridge acknowledgment.
    ack = _read_line(sock)
    if ack is None:
        raise RuntimeError("bridge closed connection during registration")
    ack_data = json.loads(ack)
    if not ack_data.get("ok"):
        raise RuntimeError("bridge rejected registration: %s" % ack)

    # Health-check line for code_exec serve:true.
    sys.stdout.write("READY %s %s\\n" % (service_id, ",".join(handler_names)))
    sys.stdout.flush()

    # Main loop: read rpc_call, dispatch, write rpc_result.
    # Frame format: <call_id>\\t<json_body>\\n (tab-separated).
    while True:
        line = _read_line(sock)
        if line is None:
            break
        if not line:
            continue
        # Split on the first tab to get call_id and JSON body.
        tab_idx = line.find("\\t")
        if tab_idx < 0:
            continue
        call_id = line[:tab_idx]
        body = line[tab_idx + 1:]
        try:
            req = json.loads(body)
        except json.JSONDecodeError:
            continue
        handler_name = req.get("handler", "")
        arguments = req.get("arguments", {})
        if handler_name not in _handlers:
            _write_line(sock, call_id + "\\t" + json.dumps({
                "error": "unknown handler: %s" % handler_name,
            }))
            continue
        try:
            result = _handlers[handler_name](arguments)
            _write_line(sock, call_id + "\\t" + json.dumps({
                "result": result,
            }))
        except Exception as exc:
            _write_line(sock, call_id + "\\t" + json.dumps({
                "error": str(exc),
                "traceback": traceback.format_exc(),
            }))

    sock.close()
    _sock = None
'''
    with open(os.path.join(sdk_dir, "_ui_runtime.py"), "w") as f:
        f.write(ui_runtime)

    with open(os.path.join(sdk_dir, "franky_ui_rpc.py"), "w") as f:
        f.write("import os, sys; sys.path.insert(0, os.path.dirname(os.path.abspath(__file__))); from _ui_runtime import handler, serve, _handlers, _sock\n")

    with open(os.path.join(sdk_dir, "__init__.py"), "w") as f:
        f.write("\n")

    # Write the service script.
    service_path = os.path.join(tmpdir, "service.py")
    with open(service_path, "w") as f:
        f.write(SERVICE_SCRIPT)

    # Start the mock bridge.
    ready_event = threading.Event()
    bridge_thread = threading.Thread(target=mock_bridge, args=(sock_path, token, ready_event))
    bridge_thread.daemon = True
    bridge_thread.start()
    ready_event.wait()  # wait for the bridge to bind

    # Start the service script.
    env = os.environ.copy()
    env["FRANKY_MCP_SOCKET"] = sock_path
    env["FRANKY_MCP_TOKEN"] = token
    env["FRANKY_SERVICE_ID"] = "test-service"
    env["PYTHONPATH"] = sdk_dir

    print(f"[main] starting service: python3 {service_path}")
    proc = subprocess.Popen(
        [sys.executable, service_path],
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )

    # Wait for the READY line on stdout.
    stdout_line = proc.stdout.readline()
    print(f"[main] stdout: {stdout_line.decode().strip()}")

    # Wait for the bridge to finish (it sends 2 calls).
    bridge_thread.join(timeout=10)

    # Check the process.
    if proc.poll() is None:
        print("[main] service still running — killing")
        proc.kill()
    stdout, stderr = proc.communicate()
    if stderr:
        print(f"[main] stderr:\n{stderr.decode()}")

    print("[main] done")


if __name__ == "__main__":
    main()
