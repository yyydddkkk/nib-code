"""Verified loopback HTTPS for Linux memory probes."""

from pathlib import Path
import ssl
import subprocess

CA_BUNDLES = (
    '/etc/ssl/certs/ca-certificates.crt',
    '/etc/pki/tls/certs/ca-bundle.crt',
    '/etc/ssl/ca-bundle.pem',
    '/etc/ssl/cacert.pem',
    '/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem',
    '/etc/ssl/cert.pem',
)
def local_tls(directory, openssl, bundle_path):
    def make(*args):
        subprocess.run([openssl, *args], cwd=directory, check=True, capture_output=True)

    make('req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1', '-subj', '/CN=Lite RSS Probe CA',
         '-keyout', 'ca.key', '-out', 'ca.crt')
    make('req', '-new', '-newkey', 'rsa:2048', '-nodes', '-subj', '/CN=127.0.0.1',
         '-keyout', 'server.key', '-out', 'server.csr')
    (directory / 'server.ext').write_text('subjectAltName=IP:127.0.0.1\nextendedKeyUsage=serverAuth\n')
    make('x509', '-req', '-days', '1', '-in', 'server.csr', '-CA', 'ca.crt', '-CAkey', 'ca.key',
         '-set_serial', '1', '-extfile', 'server.ext', '-out', 'server.crt')
    ca = directory / 'bundle.pem'
    ca.write_bytes(bundle_path.read_bytes() + b'\n' + (directory / 'ca.crt').read_bytes())
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(directory / 'server.crt', directory / 'server.key')
    return tls, ca
