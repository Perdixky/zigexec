"""Create ephemeral local certificates and run the TLS integration tests."""

import os
import pathlib
import socket
import ssl
import subprocess
import sys
import tempfile


def openssl(*args, cwd):
    subprocess.run(["openssl", *args], cwd=cwd, check=True, capture_output=True)


with tempfile.TemporaryDirectory(prefix="zigexec-tls-") as directory:
    root = pathlib.Path(directory)
    openssl("req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1",
            "-nodes", "-days", "1", "-subj", "/CN=zigexec local CA",
            "-addext", "keyUsage=critical,keyCertSign,cRLSign",
            "-keyout", "ca.key", "-out", "ca.pem", cwd=root)
    openssl("req", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1",
            "-nodes", "-subj", "/CN=localhost", "-keyout", "server.key",
            "-out", "server.csr", cwd=root)
    (root / "extensions").write_text("subjectAltName=DNS:localhost,IP:127.0.0.1\nextendedKeyUsage=serverAuth\nauthorityKeyIdentifier=keyid,issuer\n")
    openssl("x509", "-req", "-in", "server.csr", "-CA", "ca.pem", "-CAkey", "ca.key",
            "-CAcreateserial", "-days", "1", "-extfile", "extensions", "-out", "server.pem", cwd=root)
    (root / "extensions").write_text("subjectAltName=DNS:wrong.example\nextendedKeyUsage=serverAuth\nauthorityKeyIdentifier=keyid,issuer\n")
    openssl("x509", "-req", "-in", "server.csr", "-CA", "ca.pem", "-CAkey", "ca.key",
            "-CAcreateserial", "-days", "1", "-extfile", "extensions", "-out", "wrong.pem", cwd=root)
    (root / "index").touch()
    (root / "serial").write_text("01\n")
    (root / "ca.conf").write_text("""[ca]
    default_ca=local
    [local]
    database=index
    serial=serial
    new_certs_dir=.
    certificate=ca.pem
    private_key=ca.key
    default_md=sha256
    policy=subject
    [subject]
    commonName=supplied
    [extensions]
    subjectAltName=DNS:localhost,IP:127.0.0.1
    """)
    openssl("ca", "-batch", "-config", "ca.conf", "-extensions", "extensions", "-in", "server.csr",
            "-startdate", "20010101000000Z", "-enddate", "20010102000000Z", "-out", "expired.pem", cwd=root)
    test = [sys.argv[1], root / "ca.pem", root / "server.pem", root / "server.key",
            root / "expired.pem", root / "wrong.pem"]
    subprocess.run(test, check=True, timeout=20)
    subprocess.run([*test, "--default-trust"], env={**os.environ, "SSL_CERT_FILE": str(root / "ca.pem")},
                   check=True, timeout=20)
    if len(sys.argv) > 2:
        command = [sys.argv[2], "0", "--length-prefixed", "--tls-cert", root / "server.pem",
                   "--tls-key", root / "server.key"]
        with subprocess.Popen(command, stderr=subprocess.PIPE, text=True) as service:
            try:
                address = service.stderr.readline().strip().removeprefix("listening on ")
                host, port = address.split(":")
                addr = (host, int(port))
                client = ssl.create_default_context(cafile=root / "ca.pem")
                with socket.create_connection(addr, timeout=2) as idle:
                    # A first peer stalls in its handshake. The next peer can still connect.
                    with client.wrap_socket(socket.create_connection(addr, timeout=2), server_hostname="localhost") as tls:
                        frames = b"\x00\x00\x00\x04test\x00\x00\x00\x00"
                        tls.sendall(frames)
                        echoed = bytearray()
                        while len(echoed) < len(frames):
                            chunk = tls.recv(len(frames) - len(echoed))
                            assert chunk
                            echoed.extend(chunk)
                        assert echoed == frames
                        tls.unwrap().close()
            finally:
                service.terminate()
                service.wait(timeout=5)
    print("TLS passed: DNS/IP, local CA, expiry, ALPN, close_notify, truncation, handshake deadline and cancellation, independent sessions")
