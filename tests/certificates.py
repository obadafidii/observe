"""Certificates for tests, made with OpenSSL."""

import subprocess
from pathlib import Path


def make_certificates(folder: Path):
    """Writes a private authority, and certificates that it signed: `good`,
    `other` for another host, and `expired`."""

    def openssl(*args):
        subprocess.run(
            ["openssl", *args], cwd=folder, check=True, capture_output=True
        )

    key = ["-newkey", "rsa:2048", "-nodes"]
    openssl("req", "-x509", *key, "-keyout", "ca.key", "-out", "ca.pem",
            "-days", "2", "-subj", "/CN=observe tests")  # fmt: skip
    for name, hosts, start, end in (
        ("good", "DNS:localhost,IP:127.0.0.1", "2020", "2099"),
        ("other", "DNS:example.com", "2020", "2099"),
        ("expired", "DNS:localhost", "2020", "2021"),
    ):
        openssl("req", *key, "-keyout", f"{name}.key", "-out", f"{name}.csr",
                "-subj", f"/CN={name}")  # fmt: skip
        (folder / "ca.cnf").write_text(
            "[ca]\ndefault_ca=d\n[d]\nnew_certs_dir=.\ndatabase=index\n"
            "rand_serial=yes\ndefault_md=sha256\npolicy=p\nx509_extensions=e\n"
            f"[p]\ncommonName=supplied\n[e]\nsubjectAltName={hosts}\n"
        )
        (folder / "index").write_text("")
        openssl("ca", "-batch", "-config", "ca.cnf", "-cert", "ca.pem",
                "-keyfile", "ca.key", "-in", f"{name}.csr", "-out",
                f"{name}.pem", "-notext", "-startdate", f"{start}0101000000Z",
                "-enddate", f"{end}0101000000Z")  # fmt: skip
