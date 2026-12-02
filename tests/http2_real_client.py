#!/usr/bin/env python3
"""Exercise the nghttp2 server through curl and h2load, not adapter callbacks."""

import os
import socket
import subprocess
import sys
import tempfile
import time


SERVER = os.path.abspath(sys.argv[1])


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def with_server(client):
    port = free_port()
    process = subprocess.Popen(
        [SERVER, str(port)], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE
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
                ],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=True,
            )
            port = free_port()
            process = subprocess.Popen(
                [SERVER, "--tls", certificate, private_key, str(port)],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
            )
            try:
                time.sleep(0.15)
                if process.poll() is not None:
                    raise RuntimeError(process.stderr.read().decode())
                result = subprocess.run(
                    [
                        "curl",
                        "--fail-with-body",
                        "--silent",
                        "--show-error",
                        "--http2",
                        "--insecure",
                        f"https://localhost:{port}/",
                    ],
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    check=False,
                )
                if result.returncode or b"zoda nghttp2 adapter" not in result.stdout:
                    raise AssertionError(result.stderr.decode() or result.stdout.decode())
                process.wait(timeout=10)
                if process.returncode:
                    raise RuntimeError(process.stderr.read().decode())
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

    with_server(multiplexed)
    print("HTTP/2 real-client checks passed")


if __name__ == "__main__":
    main()
