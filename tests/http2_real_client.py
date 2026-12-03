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
            raise RuntimeError(process.stderr.read().decode())
        client(f"http://127.0.0.1:{port}")
        process.wait(timeout=10)
        if process.returncode:
            raise RuntimeError(process.stderr.read().decode())
    finally:
        if process.poll() is None:
            process.terminate()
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


def main():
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
            process = subprocess.Popen(
                [SERVER, certificate, private_key, str(port)],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
            )
            try:
                time.sleep(0.15)
                if process.poll() is not None:
                    raise RuntimeError(process.stderr.read().decode())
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
                if process.poll() is None:
                    process.terminate()
                    process.wait(timeout=5)

            # With one admitted connection holding its TLS handshake open, the
            # next socket is shed rather than consuming another worker slot.
            port = free_port()
            process = subprocess.Popen(
                [SERVER, certificate, private_key, str(port), "1"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
            )
            first = second = None
            try:
                time.sleep(0.15)
                first = socket.create_connection(("127.0.0.1", port), timeout=2)
                time.sleep(0.05)
                second = socket.create_connection(("127.0.0.1", port), timeout=2)
                second.settimeout(2)
                if second.recv(1) != b"":
                    raise AssertionError("over-limit HTTP/2 connection was not rejected")
            finally:
                if first is not None:
                    first.close()
                if second is not None:
                    second.close()
                if process.poll() is None:
                    process.terminate()
                    process.wait(timeout=5)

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

    def multiplexed(base):
        result = subprocess.run(
            ["h2load", "-n", "64", "-c", "1", "-m", "16", base + "/"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
        )
        if result.returncode:
            raise AssertionError(result.stdout.decode() + result.stderr.decode())
        if b"64 succeeded" not in result.stdout + result.stderr:
            raise AssertionError(result.stdout.decode() + result.stderr.decode())

    if shutil.which("h2load"):
        with_server(multiplexed)
    else:
        print("Skipping h2load multiplexing check: h2load is not installed")
    print("HTTP/2 real-client checks passed")


if __name__ == "__main__":
    main()
