"""Stands in for `tryke server` in the debugger specs.

Tryke's server cannot debug yet (https://github.com/thejchap/tryke/issues/112).
This one speaks the messages planned there: `debug: true` in a `run` request,
answered by a `debug_ready` notification once a worker waits for a debugger.
The worker runs the tests under the real debugpy. Replace this file with the
real server once it supports `debug`.

Usage: debug_server.py [--no-debug | --dead-port | --adapter-<fault>] server [tryke options]
"""

import json
import os
import socket
import subprocess
import sys
import threading
from pathlib import Path


def send(message: dict) -> None:
    sys.stdout.write(json.dumps({"jsonrpc": "2.0", **message}) + "\n")
    sys.stdout.flush()


def notify(method: str, **params) -> None:
    send({"method": method, "params": params})


def faulty_adapter(fault: str) -> int:
    """Listen as a debug adapter that never lets the debugger attach.

    It stays silent, rejects `initialize`, or drops the connection while the
    client sets its breakpoints.
    """
    listener = socket.create_server(("127.0.0.1", 0))

    def serve() -> None:
        connection, _ = listener.accept()
        stream = connection.makefile("rwb")

        def read() -> dict:
            length = int(stream.readline().split(b":")[1])
            stream.readline()
            return json.loads(stream.read(length))

        def write(message: dict) -> None:
            body = json.dumps(message).encode()
            stream.write(b"Content-Length: %d\r\n\r\n%s" % (len(body), body))
            stream.flush()

        request = read()
        if fault != "silent":
            write({
                "type": "response",
                "request_seq": request["seq"],
                "command": "initialize",
                "success": fault == "drops",
                "message": "rejected",
                "body": {"supportsConfigurationDoneRequest": True},
            })
        if fault == "drops":
            read()
            write({"type": "event", "event": "initialized"})
            read()
            connection.shutdown(socket.SHUT_RDWR)
        else:
            stream.read()

    threading.Thread(target=serve, daemon=True).start()
    return listener.getsockname()[1]


def worker(debug: bool, tests: list[str]) -> None:
    """Run the tests in this process and print one JSON object per line."""
    if debug:
        import debugpy

        host, port = debugpy.listen(("127.0.0.1", 0))
        print(json.dumps({"host": host, "port": port}), flush=True)
        debugpy.wait_for_client()
    for test in tests:
        path, name = test.split("::")
        namespace = {"__name__": Path(path).stem, "__file__": os.path.abspath(path)}
        exec(compile(Path(path).read_text(), os.path.abspath(path), "exec"), namespace)
        try:
            namespace[name]()
            outcome = {"status": "passed"}
        except Exception as error:
            outcome = {"status": "failed", "detail": {"message": str(error)}}
        print(json.dumps({"test": test, "outcome": outcome}), flush=True)


class Server:
    def __init__(self, mode: str, root: str) -> None:
        self.mode = mode
        self.root = root
        self.run_lock = threading.Lock()
        self.workers: dict[str, subprocess.Popen] = {}

    def run(self, id: int, params: dict) -> None:
        run_id = params["run_id"]
        debug = params.get("debug", False)
        counts = {"passed": 0, "failed": 0, "errors": 0}
        with self.run_lock:
            notify("run_start", run_id=run_id, tests=[])
            process = subprocess.Popen(
                [sys.executable, __file__, "worker", str(int(debug)), *params["tests"]],
                cwd=self.root,
                stdout=subprocess.PIPE,
                text=True,
            )
            self.workers[run_id] = process
            for line in process.stdout:
                message = json.loads(line)
                if "port" in message:
                    if self.mode == "--dead-port":
                        message["port"] = 1
                    elif self.mode.startswith("--adapter-"):
                        message["port"] = faulty_adapter(self.mode.removeprefix("--adapter-"))
                    notify(
                        "debug_ready",
                        run_id=run_id,
                        adapter="debugpy",
                        pid=process.pid,
                        **message,
                    )
                    continue
                path, name = message["test"].split("::")
                counts[message["outcome"]["status"]] += 1
                test = {"name": name, "file_path": path, "module_path": Path(path).stem}
                result = {"test": test, "outcome": message["outcome"], "stdout": "", "stderr": ""}
                notify("test_complete", run_id=run_id, result=result)
            process.wait()
            del self.workers[run_id]
            send({"id": id, "result": {"run_id": run_id, "summary": counts}})
            notify("run_complete", run_id=run_id, summary=counts)

    def handle(self, request: dict) -> None:
        method, params, id = request["method"], request["params"], request["id"]
        if method == "run":
            threading.Thread(target=self.run, args=(id, params), daemon=True).start()
        elif method == "initialize":
            debug = {} if self.mode == "--no-debug" else {"debug": True}
            send({"id": id, "result": {"version": "0", "capabilities": {"cancel": True, **debug}}})
        elif method == "cancel":
            process = self.workers.get(params["run_id"])
            if process:
                process.kill()
            send({"id": id, "result": {"accepted": process is not None}})
        else:
            send({"id": id, "result": "ok"})


def main() -> None:
    if sys.argv[1] == "worker":
        worker(sys.argv[2] == "1", sys.argv[3:])
        return
    server = Server(sys.argv[1], sys.argv[sys.argv.index("--root") + 1])
    for line in sys.stdin:
        server.handle(json.loads(line))
    for process in list(server.workers.values()):
        process.kill()


main()
