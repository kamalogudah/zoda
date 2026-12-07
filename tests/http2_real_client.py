#!/usr/bin/env python3
"""Exercise the nghttp2 server through curl and h2load, not adapter callbacks."""

import os
import concurrent.futures
import socket
import subprocess
import sys
import tempfile
import time
import shutil
import threading
import ssl


SERVER = os.path.abspath(sys.argv[1])
PROBE = os.path.abspath(sys.argv[2]) if len(sys.argv) > 2 else SERVER


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def with_server(client):
    port = free_port()
    process = subprocess.Popen(
        [PROBE, str(port)], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE
    )
    try:
        time.sleep(0.15)
        if process.poll() is not None:
            raise RuntimeError(process.stderr.read().decode(errors="replace"))
        client(f"http://127.0.0.1:{port}")
        process.wait(timeout=10)
        if process.returncode:
            raise RuntimeError(process.stderr.read().decode())
    finally:
        stop_server(process)


def start_server(certificate, private_key, port, max_connections=None, timeout_ms=None, budgets_ms=None):
    args = [SERVER, certificate, private_key, str(port)]
    if max_connections is not None:
        args.append(str(max_connections))
        if budgets_ms is not None:
            args.extend(str(value) for value in budgets_ms)
        elif timeout_ms is not None:
            args.extend([str(timeout_ms)] * 6)
    process = subprocess.Popen(args, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise RuntimeError(process.stderr.read().decode(errors="replace"))
        ready = subprocess.run(
            ["curl", "--silent", "--show-error", "--http2", "-k", f"https://localhost:{port}/"],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=2, check=False,
        )
        if ready.returncode == 0:
            return process
        time.sleep(0.03)
    stop_server(process)
    raise TimeoutError(f"production HTTP/2 server did not become ready on port {port}")
    return process


def stop_server(process):
    if process.poll() is None:
        process.terminate()
    try:
        process.wait(timeout=5)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait(timeout=5)


def curl(url, *args, input_bytes=None):
    return subprocess.run(
        ["curl", "--fail-with-body", "--silent", "--show-error", "--http2-prior-knowledge", *args, url],
        input=input_bytes,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )


def expect_curl(url, *args, input_bytes=None, code):
    result = curl(url, *args, "--write-out", "\n%{http_code}", input_bytes=input_bytes)
    if result.returncode and not result.stdout.endswith(b"\n" + str(code).encode()):
        raise AssertionError(result.stderr.decode() or result.stdout.decode())
    if not result.stdout.endswith(b"\n" + str(code).encode()):
        raise AssertionError(f"expected HTTP {code}: {result.stdout[-80:]!r}")
    return result.stdout


def h2_frame(ftype, flags, stream_id, payload):
    length = len(payload)
    header = bytes([
        (length >> 16) & 0xFF, (length >> 8) & 0xFF, length & 0xFF,
        ftype, flags,
        (stream_id >> 24) & 0x7F, (stream_id >> 16) & 0xFF,
        (stream_id >> 8) & 0xFF, stream_id & 0xFF,
    ])
    return header + payload


def hpack_literal(name, value):
    name = name.encode()
    value = value.encode()
    return b"\x00" + bytes([len(name)]) + name + bytes([len(value)]) + value


def h2_request_headers(method="GET", path="/", authority="localhost"):
    return (
        hpack_literal(":method", method)
        + hpack_literal(":scheme", "https")
        + hpack_literal(":path", path)
        + hpack_literal(":authority", authority)
    )


def tls_h2_socket(port, receive_buffer=None):
    context = ssl.create_default_context()
    context.check_hostname = False
    context.verify_mode = ssl.CERT_NONE
    context.set_alpn_protocols(["h2"])
    raw = socket.create_connection(("127.0.0.1", port), timeout=2)
    if receive_buffer is not None:
        raw.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, receive_buffer)
    client = context.wrap_socket(raw, server_hostname="localhost")
    client.sendall(b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" + h2_frame(4, 0, 0, b""))
    return client


def backpressure_closed(certificate, private_key):
    # A client that stops reading must not let the server retain or flush an
    # unbounded response: the write deadline closes the stalled connection and
    # the retained response budget stays bounded.
    port = free_port()
    process = start_server(certificate, private_key, port, 8, 350)
    client = None
    try:
        client = tls_h2_socket(port, receive_buffer=8192)
        body = b"x" * (1024 * 1024)
        client.sendall(h2_frame(1, 0x04, 1, h2_request_headers("POST", "/echo")))
        chunk = 16384
        for offset in range(0, len(body), chunk):
            piece = body[offset:offset + chunk]
            flags = 0x01 if offset + chunk >= len(body) else 0
            client.sendall(h2_frame(0, flags, 1, piece))
        # Stop reading so the echoed response stalls the server's flush.
        time.sleep(1.0)
        received = 0
        closed = False
        client.settimeout(2)
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            try:
                data = client.recv(65536)
            except (ssl.SSLError, ConnectionResetError, socket.timeout, OSError):
                closed = True
                break
            if not data:
                closed = True
                break
            received += len(data)
        if not closed:
            raise AssertionError("backpressured HTTP/2 connection was not closed")
        if received >= len(body):
            raise AssertionError("server flushed the full response despite backpressure")
    finally:
        if client is not None:
            client.close()
        stop_server(process)


def stress_bounded_memory(certificate, private_key):
    # Sustained multiplexed load must stay within a calculable memory envelope
    # and the listener must keep serving afterwards.
    port = free_port()
    process = start_server(certificate, private_key, port)
    sampler_stop = threading.Event()
    peak_rss_kib = [0]

    def sample():
        while not sampler_stop.is_set():
            try:
                with open(f"/proc/{process.pid}/status") as status:
                    for line in status:
                        if line.startswith("VmRSS:"):
                            peak_rss_kib[0] = max(peak_rss_kib[0], int(line.split()[1]))
                            break
            except FileNotFoundError:
                return
            sampler_stop.wait(0.02)

    sampler = threading.Thread(target=sample)
    sampler.start()
    try:
        with tempfile.TemporaryDirectory() as directory:
            data_file = os.path.join(directory, "body.bin")
            with open(data_file, "wb") as handle:
                handle.write(b"y" * (64 * 1024))
            result = subprocess.run(
                ["h2load", "-n", "2000", "-c", "16", "-m", "32", "-d", data_file,
                 f"https://localhost:{port}/echo"],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False, timeout=60,
            )
            output = result.stdout + result.stderr
            if result.returncode or b"2000 succeeded" not in output:
                raise AssertionError("stress h2load failed:\n" + output.decode(errors="replace"))
        # Default process budgets retain at most 64 MiB each of request bodies,
        # response bodies, and headers; allow generous headroom for nghttp2/OpenSSL
        # session state, allocator metadata, and transient dispatch copies.
        envelope_kib = 256 * 1024
        if peak_rss_kib[0] > envelope_kib:
            raise AssertionError(
                f"HTTP/2 stress RSS {peak_rss_kib[0]} KiB exceeded envelope {envelope_kib} KiB"
            )
        recovered = subprocess.run(
            ["curl", "--silent", "--show-error", "--http2", "--cacert", certificate,
             f"https://localhost:{port}/"],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=5, check=False,
        )
        if recovered.returncode or b"zoda production http2 listener" not in recovered.stdout:
            raise AssertionError("listener did not recover after stress: "
                                 + recovered.stderr.decode(errors="replace"))
    finally:
        sampler_stop.set()
        sampler.join()
        stop_server(process)


def main():
    missing = [tool for tool in ("curl", "h2load", "openssl") if not shutil.which(tool)]
    if missing:
        raise RuntimeError(
            "HTTP/2 real-client prerequisites missing: " + ", ".join(missing)
            + ". Install curl, nghttp2-client (h2load), and openssl."
        )
    for tool, args in (("curl", ["--version"]), ("h2load", ["--version"]), ("openssl", ["version"])):
        version = subprocess.run([tool, *args], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, check=False)
        print(f"{tool}: {version.stdout.decode(errors='replace').splitlines()[0]}")

    with_server(lambda base: expect_curl(base + "/", code=200))
    with_server(lambda base: expect_curl(base + "/missing", code=404))
    payload = b"HTTP/2 request body integration"
    with_server(
        lambda base: expect_curl(
            base + "/echo", "--data-binary", "@-", input_bytes=payload, code=200
        )
    )
    with_server(
        lambda base: expect_curl(
            base + "/echo",
            "--data-binary",
            "@-",
            input_bytes=b"x" * (1024 * 1024 + 1),
            code=413,
        )
    )

    def repeated_headers(base):
        result = curl(base + "/", "--include")
        if result.returncode:
            raise AssertionError(result.stderr.decode())
        headers = result.stdout.lower().split(b"\r\n\r\n", 1)[0]
        if (
            headers.count(b"set-cookie:") != 2
            or b"connection: close" in headers
            or b"x-internal:" in headers
        ):
            raise AssertionError(f"HTTP/2 response header conversion failed: {headers!r}")

    with_server(repeated_headers)

    def tls_alpn():
        with tempfile.TemporaryDirectory() as directory:
            certificate = os.path.join(directory, "cert.pem")
            private_key = os.path.join(directory, "key.pem")
            subprocess.run(
                [
                    "openssl",
                    "req",
                    "-x509",
                    "-newkey",
                    "rsa:2048",
                    "-nodes",
                    "-keyout",
                    private_key,
                    "-out",
                    certificate,
                    "-days",
                    "1",
                    "-subj",
                    "/CN=localhost",
                    "-addext",
                    "subjectAltName=DNS:localhost",
                ],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=True,
            )
            mismatched_key = os.path.join(directory, "mismatched-key.pem")
            subprocess.run(
                ["openssl", "genpkey", "-algorithm", "RSA", "-out", mismatched_key],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=True,
            )
            invalid = subprocess.run(
                [SERVER, certificate, mismatched_key, str(free_port())],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
                check=False,
                timeout=5,
            )
            if invalid.returncode == 0:
                raise AssertionError("TLS listener accepted a mismatched private key")

            port = free_port()
            process = start_server(certificate, private_key, port)
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=2) as malformed:
                    malformed.sendall(b"not a TLS client hello")
                result = subprocess.run(
                    [
                        "curl",
                        "--fail-with-body",
                        "--silent",
                        "--show-error",
                        "--http2",
                        "--cacert",
                        certificate,
                        f"https://localhost:{port}/",
                    ],
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    check=False,
                )
                if result.returncode or b"zoda production http2 listener" not in result.stdout:
                    raise AssertionError(result.stderr.decode() or result.stdout.decode())

                def tls_request(_):
                    response = subprocess.run(
                        [
                            "curl", "--fail", "--silent", "--show-error", "--http2",
                            "--cacert", certificate, f"https://localhost:{port}/",
                        ],
                        stdout=subprocess.PIPE,
                        stderr=subprocess.PIPE,
                        check=False,
                        timeout=5,
                    )
                    if response.returncode or b"zoda production http2 listener" not in response.stdout:
                        raise AssertionError(response.stderr.decode() or response.stdout.decode())

                with concurrent.futures.ThreadPoolExecutor(max_workers=8) as executor:
                    list(executor.map(tls_request, range(8)))
            finally:
                stop_server(process)

            # TLS handshake deadline: an accepted peer that sends no ClientHello
            # is closed on the configured absolute handshake budget.
            port = free_port()
            process = start_server(certificate, private_key, port, 1, 350)
            try:
                slow = socket.create_connection(("127.0.0.1", port), timeout=2)
                slow.settimeout(2)
                if slow.recv(1) != b"":
                    raise AssertionError("silent TLS peer received unexpected server bytes")
                slow.close()
                recovered = subprocess.run(
                    ["curl", "--silent", "--show-error", "--http2", "--cacert", certificate,
                     f"https://localhost:{port}/"],
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=3, check=False,
                )
                if recovered.returncode or b"zoda production http2 listener" not in recovered.stdout:
                    raise AssertionError("connection slot did not recover after handshake timeout: "
                                         + recovered.stderr.decode(errors="replace"))
            finally:
                stop_server(process)

            # The initial client preface and each HTTP/2 frame have absolute
            # budgets; trickling a frame header cannot keep the worker forever.
            for payload, label in (
                (b"P", "initial preface"),
                (b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" + b"\x00\x00\x00\x04\x00\x00\x00\x00\x00" + b"\x00\x00", "frame header"),
                (b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" + b"\x00\x00\x00\x04\x00\x00\x00\x00\x00", "idle"),
            ):
                port = free_port()
                process = start_server(certificate, private_key, port, 8, 350)
                client = None
                try:
                    context = ssl.create_default_context()
                    context.check_hostname = False
                    context.verify_mode = ssl.CERT_NONE
                    context.set_alpn_protocols(["h2"])
                    client = context.wrap_socket(
                        socket.create_connection(("127.0.0.1", port), timeout=2),
                        server_hostname="localhost",
                    )
                    client.settimeout(2)
                    client.sendall(payload)
                    time.sleep(0.6)
                    client.settimeout(1)
                    closed = False
                    while True:
                        try:
                            received = client.recv(4096)
                        except (ssl.SSLError, ConnectionResetError):
                            closed = True
                            break
                        except socket.timeout:
                            break
                        if not received:
                            closed = True
                            break
                    if not closed:
                        raise AssertionError(f"{label} timeout left connection open")
                finally:
                    if client is not None:
                        client.close()
                    stop_server(process)

            # With one admitted connection holding its TLS handshake open, the
            # next socket is shed rather than consuming another worker slot.
            port = free_port()
            process = start_server(certificate, private_key, port, 1)
            first = second = None
            try:
                first = socket.create_connection(("127.0.0.1", port), timeout=2)
                # Complete TLS on the first socket so it remains an admitted
                # connection while the second connection probes overload.
                first.close()
                tls_first = subprocess.Popen(
                    ["openssl", "s_client", "-connect", f"localhost:{port}", "-CAfile", certificate, "-alpn", "h2"],
                    stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                )
                time.sleep(0.2)
                second = socket.create_connection(("127.0.0.1", port), timeout=2)
                second.settimeout(2)
                if second.recv(1) != b"":
                    raise AssertionError("over-limit HTTP/2 connection was not rejected")
                tls_first.terminate()
                tls_first.wait(timeout=3)
                first = None
                deadline = time.monotonic() + 3
                while time.monotonic() < deadline:
                    recovered = subprocess.run(
                        ["curl", "--silent", "--show-error", "--http2", "--cacert", certificate,
                         f"https://localhost:{port}/"],
                        stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=4, check=False,
                    )
                    if recovered.returncode == 0:
                        break
                    time.sleep(0.05)
                else:
                    raise AssertionError("connection slot did not recover after the admitted peer disconnected")
            finally:
                if first is not None:
                    first.close()
                if second is not None:
                    second.close()
                stop_server(process)

            # A TLS client with no ALPN acknowledgement receives no HTTP
            # response and cannot fall through to the HTTP/1 implementation.
            port = free_port()
            process = subprocess.Popen(
                [SERVER, certificate, private_key, str(port)],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
            )
            try:
                time.sleep(0.15)
                no_alpn = subprocess.run(
                    [
                        "openssl", "s_client", "-connect", f"localhost:{port}",
                        "-CAfile", certificate, "-alpn", "http/1.1", "-brief",
                    ],
                    input=b"GET / HTTP/1.1\r\nHost: localhost\r\n\r\n",
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    check=False,
                    timeout=5,
                )
                if b"ALPN protocol:" in no_alpn.stderr or b"HTTP/" in no_alpn.stdout:
                    raise AssertionError(no_alpn.stderr.decode(errors="replace") + no_alpn.stdout.decode(errors="replace"))
            finally:
                if process.poll() is None:
                    process.terminate()
                    process.wait(timeout=5)

            # The dedicated h2 listener must not silently become an HTTP/1
            # listener when the client offers only http/1.1.
            port = free_port()
            process = subprocess.Popen(
                [SERVER, certificate, private_key, str(port)],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
            )
            try:
                time.sleep(0.15)
                result = subprocess.run(
                    [
                        "curl", "--silent", "--show-error", "--http1.1",
                        "--cacert", certificate, f"https://localhost:{port}/",
                    ],
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    check=False,
                    timeout=5,
                )
                if result.returncode == 0:
                    raise AssertionError("h2-only TLS endpoint accepted HTTP/1.1")
            finally:
                if process.poll() is None:
                    process.terminate()
                    process.wait(timeout=5)

    tls_alpn()

    def load_test(base, connections, streams):
        result = subprocess.run(
            ["h2load", "-n", "128", "-c", str(connections), "-m", str(streams), base + "/"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
            timeout=20,
        )
        output = result.stdout + result.stderr
        expected = b"128 succeeded"
        if result.returncode or expected not in output:
            raise AssertionError(
                f"h2load failed (connections={connections}, streams={streams}):\n"
                + output.decode(errors="replace")
            )

    # Production TLS runtime: test the independent multiplexing and TCP-client
    # dimensions against the bounded multi-connection listener.
    with tempfile.TemporaryDirectory() as directory:
        certificate = os.path.join(directory, "cert.pem")
        private_key = os.path.join(directory, "key.pem")
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                        "-keyout", private_key, "-out", certificate, "-days", "1",
                        "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost"],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
        port = free_port()
        process = start_server(certificate, private_key, port)
        try:
            def production_load(connections, streams):
                result = subprocess.run(
                    ["h2load", "-n", "128", "-c", str(connections), "-m", str(streams),
                     f"https://localhost:{port}/"],
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False, timeout=20,
                )
                output = result.stdout + result.stderr
                if result.returncode or b"128 succeeded" not in output:
                    raise AssertionError(f"production h2load failed ({connections=}, {streams=}):\n"
                                         + output.decode(errors="replace"))
            production_load(1, 16)
            production_load(8, 1)
        finally:
            stop_server(process)

        # Adversarial integration: a non-reading client is closed on the write
        # deadline, and sustained multiplexed load stays within a bounded RSS.
        backpressure_closed(certificate, private_key)
        stress_bounded_memory(certificate, private_key)

    # Keep the h2c probe checks as adapter-level coverage, distinct from the
    # production listener integration above.
    with_server(lambda base: load_test(base, connections=1, streams=16))
    print("HTTP/2 real-client checks passed")


if __name__ == "__main__":
    main()
