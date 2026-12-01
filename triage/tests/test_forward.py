import os
import shutil
import signal
import socket
import subprocess
import tempfile
import threading
import time
import unittest
from pathlib import Path

FORWARD = Path(__file__).resolve().parent.parent / "bin" / "forward"


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def wait_until(check, timeout=5):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if check():
            return True
        time.sleep(0.02)
    return False


class EchoServer:
    def __init__(self, path):
        self.sock = socket.socket(socket.AF_UNIX)
        self.sock.bind(path)
        self.sock.listen(8)
        threading.Thread(target=self.serve, daemon=True).start()

    def serve(self):
        while True:
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            threading.Thread(target=self.echo, args=(conn,), daemon=True).start()

    def echo(self, conn):
        with conn:
            while data := conn.recv(4096):
                conn.sendall(data)

    def close(self):
        self.sock.close()


class SlowServer(EchoServer):
    def echo(self, conn):
        with conn:
            got = b""
            while data := conn.recv(4096):
                got += data
            time.sleep(0.2)
            conn.sendall(b"re:" + got)


class ForwardTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.path = str(self.tmp / "proxy.sock")
        self.port = free_port()
        self.proc = None

    def start(self):
        self.proc = subprocess.Popen([str(FORWARD), str(self.port), self.path], stderr=subprocess.PIPE)
        self.addCleanup(self.stop)
        self.assertTrue(wait_until(self.listening), "forwarder did not listen")

    def stop(self):
        if self.proc.poll() is None:
            self.proc.kill()
        self.proc.wait()
        self.proc.stderr.close()

    def listening(self):
        try:
            socket.create_connection(("127.0.0.1", self.port), timeout=1).close()
            return True
        except OSError:
            return False

    def roundtrip(self, payload):
        with socket.create_connection(("127.0.0.1", self.port), timeout=5) as c:
            c.sendall(payload)
            got = b""
            while len(got) < len(payload):
                chunk = c.recv(65536)
                if not chunk:
                    break
                got += chunk
            return got

    def test_round_trip_and_second_connection(self):
        server = EchoServer(self.path)
        self.addCleanup(server.close)
        self.start()
        payload = os.urandom(200_000)
        self.assertEqual(self.roundtrip(payload), payload)
        self.assertEqual(self.roundtrip(b"again"), b"again")

    def test_half_closed_client_still_gets_the_reply(self):
        server = SlowServer(self.path)
        self.addCleanup(server.close)
        self.start()
        with socket.create_connection(("127.0.0.1", self.port), timeout=5) as c:
            c.sendall(b"ping")
            c.shutdown(socket.SHUT_WR)
            got = b""
            while chunk := c.recv(4096):
                got += chunk
        self.assertEqual(got, b"re:ping")

    def test_missing_socket_closes_connection_and_survives(self):
        self.start()
        with socket.create_connection(("127.0.0.1", self.port), timeout=5) as c:
            c.settimeout(5)
            self.assertEqual(c.recv(10), b"")
        self.assertIsNone(self.proc.poll())
        server = EchoServer(self.path)
        self.addCleanup(server.close)
        self.assertEqual(self.roundtrip(b"late"), b"late")

    def test_sigterm_exits_zero(self):
        self.start()
        self.proc.send_signal(signal.SIGTERM)
        self.assertEqual(self.proc.wait(timeout=5), 0)

    def test_usage_error(self):
        proc = subprocess.run([str(FORWARD)], capture_output=True, text=True)
        self.assertEqual(proc.returncode, 2)
        self.assertIn("usage", proc.stderr)
        proc = subprocess.run([str(FORWARD), "x", "y"], capture_output=True, text=True)
        self.assertEqual(proc.returncode, 2)


if __name__ == "__main__":
    unittest.main()
