#!/usr/bin/env python3
"""A stand-in OpenBao over TLS for tests/openbao-cli.bats, started by the stub kubectl as its port-forward.

State is files under STUB_BAO_DIR: tokens (the valid ones), issued, requests, kv/<mount>/<path>/<version>, recovery-key.
Opt-in knobs, each "METHOD path-part": STUB_PAUSE (do it, touch `paused`, wait STUB_PAUSE_SECONDS, then answer), STUB_FAIL (500, or
STUB_FAIL_STATUS, nothing done, with the request body as the server's error text), STUB_DROP (do it, then close without an answer),
STUB_BUMP (after the answer the path gets one more version). STUB_ROOT_ENABLED=1 opens
sys/generate-root. STUB_MANGLE=1 stores a value one byte longer than it was sent.
For scripts/openbao-restore.sh (tests/openbao-snapshot.bats): a snapshot sent to sys/storage/raft/snapshot is written to `restored`;
STUB_SEAL_MISMATCH=1 refuses it as a store with another unseal key does; STUB_ROOT_ACCESSOR=1 lists one accessor of a root token.
After a restore the tokens of before are gone, unless STUB_OLD_LOOKUPS=N (they answer N more lookups; "always": for ever).
STUB_CLOSE_503=1: revoke-self and lookup-self of a token of before answer 503 once its revocation was asked. STUB_GARBLE
"METHOD path-part" answers 200 with STUB_GARBLE_BODY (a cut-off list). STUB_MOUNTS_WITHOUT=NAME/ leaves a mount out.
STUB_ENDED_ACCESSOR=1 lists an accessor that the server calls invalid. STUB_RESTORE_KV=DIR: the values a restore brings (DIR
becomes kv/; tests/openbao-rehearsal.bats).
For scripts/openbao-ca.sh (tests/openbao-ca.bats): a pki engine under pki/ whose keys and CSRs are made by openssl; STUB_CSR_CN gives
the CSR another name, STUB_CSR_SAN makes it ask for that subjectAltName, STUB_CSR_CURVE names another curve for it.
STUB_CSR_BAD_SIGNATURE=1 breaks its signature. STUB_WRONG_READBACK=1 answers a read of an issuer by name with another certificate.
"""

import base64
import json
import os
import shutil
import ssl
import subprocess
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any
from urllib.parse import unquote

DIR = Path(os.environ["STUB_BAO_DIR"])
Answer = tuple[int, dict[str, Any] | None]


def lines(name: str) -> list[str]:
    path = DIR / name
    return path.read_text().split() if path.exists() else []


def issue(kind: str) -> str:
    count = len(lines("issued")) + 1
    token = f"s.stub-{kind}-token-{count:04d}"
    with (DIR / "issued").open("a") as issued:
        issued.write(token + "\n")
    with (DIR / "tokens").open("a") as tokens:
        tokens.write(token + "\n")
    return token


# as long as a root token of this stand-in: encoded_token is the token XOR this, in base64 without padding, as OpenBao answers
OTP = "stub-otp-0123456789abc"


def xor(data: bytes) -> bytes:
    return bytes(a ^ b for a, b in zip(data, OTP.encode(), strict=True))


def versions(folder: Path) -> list[int]:
    return sorted(int(p.name) for p in folder.glob("*") if p.is_file())


def knob(name: str, method: str, path: str) -> bool:
    value = os.environ.get(name, "")
    if not value:
        return False
    want_method, part = value.split(" ", 1)
    return method == want_method and part in path


def kv(method: str, path: str, query: str, body: dict[str, Any]) -> Answer:
    mount, kind, rest = (path.split("/", 2) + [""])[:3]
    folder = DIR / "kv" / mount / unquote(rest)
    if kind == "metadata" and "list=true" in query:
        names = sorted(p.name + "/" if any(c.is_dir() for c in p.iterdir()) else p.name for p in folder.glob("*") if p.is_dir())
        return (200, {"data": {"keys": names}}) if names else (404, {"errors": []})
    have = versions(folder)
    last = have[-1] if have else 0
    if kind == "metadata":
        if not last:
            return 404, {"errors": []}
        return 200, {"data": {"current_version": last, "updated_time": "2026-01-02T03:04:05Z"}}
    if method == "GET":
        if not last:
            return 404, {"errors": []}
        return 200, {"data": {"data": {"value": (folder / str(last)).read_bytes().decode()}, "metadata": {"version": last}}}
    if body["options"]["cas"] != last:
        return 400, {"errors": ["check-and-set parameter did not match the current version"]}
    folder.mkdir(parents=True, exist_ok=True)
    (folder / str(last + 1)).write_text(body["data"]["value"] + ("x" if os.environ.get("STUB_MANGLE") else ""), newline="")
    return 200, {"data": {"version": last + 1}}


def recovery(method: str, path: str, body: dict[str, Any]) -> Answer:
    active = DIR / "recovery-key"
    pending = DIR / "recovery-pending"
    if path == "sys/seal-status":
        return 200, {"t": 1 if active.exists() else 0, "n": 1 if active.exists() else 0}
    if path == "sys/rotate/recovery/verify":
        if not pending.exists() or body["key"] != pending.read_text() or body["nonce"] != "stub-verify-nonce":
            return 400, {"errors": ["no"]}
        pending.rename(active)
        return 200, {"data": {"complete": True}}
    if method == "GET":
        return 200, {"data": {"started": pending.exists()}}
    if method == "DELETE":
        pending.unlink(missing_ok=True)
        return 204, None
    key = base64.b64encode(b"stub-recovery-key-made-up-32byte").decode()
    pending.write_text(key)
    return 200, {"data": {"keys_base64": [key], "verification_nonce": "stub-verify-nonce"}}


def generate_root(method: str, path: str, body: dict[str, Any]) -> Answer:
    if path == "sys/decode-token":
        if body["otp"] != OTP:
            return 400, {"errors": ["no"]}
        encoded = body["encoded_token"]
        return 200, {"data": {"token": xor(base64.b64decode(encoded + "=" * (-len(encoded) % 4))).decode()}}
    if not os.environ.get("STUB_ROOT_ENABLED"):
        return 405, {"errors": ["unsupported operation"]}
    attempt = DIR / "root-attempt"
    if path == "sys/generate-root/update":
        if not attempt.exists() or body["nonce"] != "stub-nonce" or body["key"] != (DIR / "recovery-key").read_text():
            return 400, {"errors": ["invalid key"]}
        attempt.unlink()
        # the token exists from here on, decoded or not
        return 200, {"complete": True, "encoded_token": base64.b64encode(xor(issue("root").encode())).decode().rstrip("=")}
    if method == "GET":
        return 200, {"started": attempt.exists()}
    if method == "DELETE":
        attempt.unlink(missing_ok=True)
        return 204, None
    attempt.touch()
    return 200, {"started": True, "nonce": "stub-nonce", "otp": OTP}


def operator(method: str, path: str, body: dict[str, Any]) -> Answer:
    if path == "sys/mounts":
        kinds = {"apps/": "kv", "platform/": "kv", "sys/": "system", "identity/": "identity", "cubbyhole/": "cubbyhole"}
        kinds.pop(os.environ.get("STUB_MOUNTS_WITHOUT", ""), None)
        if (DIR / "pki" / "issuers").exists():
            kinds["pki/"] = "pki"
        return 200, {"data": {name: {"type": kind, "options": {"version": "2"} if kind == "kv" else None} for name, kind in kinds.items()}}
    if path == "sys/storage/raft/configuration":
        servers = [{"node_id": f"openbao-{i}", "voter": True} for i in range(3)]
        return 200, {"data": {"config": {"servers": servers}}}
    root = bool(os.environ.get("STUB_ROOT_ACCESSOR")) and not (DIR / "root-revoked").exists()
    if path == "auth/token/accessors":
        gone = ["stub-accessor-gone"] if os.environ.get("STUB_ENDED_ACCESSOR") else []
        return 200, {"data": {"keys": gone + ["stub-accessor-admin"] + (["stub-accessor-root"] if root else [])}}
    if path == "auth/token/lookup-accessor":
        if body["accessor"] == "stub-accessor-gone":
            return 400, {"errors": ["1 error occurred:\n\t* invalid accessor\n\n"]}
        return 200, {"data": {"policies": ["root"] if body["accessor"] == "stub-accessor-root" else ["bao-admin", "default"]}}
    (DIR / "root-revoked").touch()
    return 204, None


def make_csr(folder: Path, body: dict[str, Any]) -> Answer:
    """pki/intermediate/generate/internal: the key stays in the stand-in's folder, only the CSR comes out."""
    count = len(list(folder.glob("key-*"))) + 1
    key = folder / f"key-{count}"
    cn = os.environ.get("STUB_CSR_CN") or body["common_name"]
    args = ["openssl", "req", "-new", "-newkey", "ec", "-pkeyopt", f"ec_paramgen_curve:{os.environ.get('STUB_CSR_CURVE', 'P-256')}", "-nodes"]
    args += ["-keyout", str(key), "-subj", f"/CN={cn}"]
    if os.environ.get("STUB_CSR_SAN"):
        args += ["-addext", f"subjectAltName={os.environ['STUB_CSR_SAN']}"]
    csr = subprocess.run(args, check=True, capture_output=True, text=True).stdout  # noqa: S603
    if os.environ.get("STUB_CSR_BAD_SIGNATURE"):
        lines_of = csr.strip().split("\n")
        der = bytearray(base64.b64decode("".join(lines_of[1:-1])))
        der[-1] ^= 1
        body_text = base64.encodebytes(bytes(der)).decode()
        csr = f"{lines_of[0]}\n{body_text}{lines_of[-1]}\n"
    return 200, {"data": {"csr": csr, "key_id": key.name}}


def set_signed(folder: Path, body: dict[str, Any]) -> Answer:
    """pki/intermediate/set-signed: one issuer per certificate; only the first one, of the last key made, has a key."""
    end = "-----END CERTIFICATE-----"
    certificates = [part.strip() + "\n" + end + "\n" for part in body["certificate"].split(end) if part.strip()]
    keys = sorted(folder.glob("key-*"), key=lambda k: int(k.name[4:]))
    mapping = {}
    for i, certificate in enumerate(certificates):
        known = [f.stem for f in (folder / "issuers").glob("*.json") if json.loads(f.read_text())["certificate"] == certificate]
        name = known[0] if known else f"issuer-{len(list((folder / 'issuers').glob('*.json'))) + 1}"
        key_id = keys[-1].name if i == 0 else ""
        if not known:
            (folder / "issuers" / f"{name}.json").write_text(json.dumps({"certificate": certificate, "key_id": key_id}))
            mapping[name] = key_id
    return 200, {"data": {"mapping": mapping, "imported_issuers": list(mapping)}}


def pki(method: str, path: str, query: str, body: dict[str, Any]) -> Answer:
    folder = DIR / "pki"
    stored = {
        "pki/roles/orrery-gateway": "role.json",
        "sys/policies/acl/issuer-cert-manager": "policy",
        "auth/kubernetes/role/issuer-cert-manager": "authrole.json",
    }
    if path == "sys/mounts/pki" and method == "POST":
        (folder / "issuers").mkdir(parents=True)
        return 204, None
    if path in stored:
        file = folder / stored[path]
        if method == "POST":
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_text(body["policy"] if file.name == "policy" else json.dumps(body))
            return 204, None
        if not file.exists():
            return 404, {"errors": []}
        return 200, {"data": {"policy": file.read_text()} if file.name == "policy" else json.loads(file.read_text())}
    if not folder.joinpath("issuers").exists():
        return 404, {"errors": ["no handler for route"]}
    if path == "sys/mounts/pki/tune":
        ttl = folder / "max_lease_ttl"
        if method == "POST":
            ttl.write_text(str(body["max_lease_ttl"]))
            return 204, None
        return 200, {"data": {"max_lease_ttl": int(ttl.read_text()) if ttl.exists() else 2764800}}
    if path == "pki/issuers":
        names = sorted(f.stem for f in (folder / "issuers").glob("*.json"))
        return (200, {"data": {"keys": names}}) if names else (404, {"errors": []})
    if path.startswith("pki/issuer/"):
        name = path.removeprefix("pki/issuer/")
        if name == "default" and (folder / "default").exists():
            name = (folder / "default").read_text()
        file = folder / "issuers" / f"{name}.json"
        if not file.exists():
            return 404, {"errors": []}
        data = json.loads(file.read_text())
        if os.environ.get("STUB_WRONG_READBACK"):
            data["certificate"] = Path(os.environ["STUB_BAO_CERT_FILE"]).read_text()
        return 200, {"data": data}
    if path == "pki/config/issuers":
        if method == "POST":
            (folder / "default").write_text(body["default"])
            return 200, {"data": {}}
        return 200, {"data": {"default": (folder / "default").read_text() if (folder / "default").exists() else ""}}
    if path == "pki/intermediate/generate/internal":
        return make_csr(folder, body)
    if path == "pki/intermediate/set-signed":
        return set_signed(folder, body)
    return 404, {"errors": ["no handler for route"]}


def old_token(path: str) -> Answer | None:
    """A token of before the restore: gone, or still answered for a while (STUB_OLD_LOOKUPS); STUB_CLOSE_503 breaks its end."""
    if os.environ.get("STUB_CLOSE_503"):
        if path == "auth/token/revoke-self":
            (DIR / "closing").touch()
            return 503, {"errors": ["stub: sealed"]}
        if path == "auth/token/lookup-self" and (DIR / "closing").exists():
            return 503, {"errors": ["stub: sealed"]}
    left = os.environ.get("STUB_OLD_LOOKUPS", "0")
    if path == "auth/token/lookup-self" and left != "0":
        count = len(lines("old_lookups"))
        if left == "always" or count < int(left):
            (DIR / "old_lookups").open("a").write("x\n")
            return 200, {"data": {}}
    return 403, {"errors": ["permission denied"]}


def route(method: str, path: str, query: str, token: str, body: dict[str, Any]) -> Answer:
    if path == "auth/kubernetes/login":
        if body.get("jwt") != "stub.service-account.jwt" or body.get("role") != "bao-admin":
            return 403, {"errors": ["permission denied"]}
        return 200, {"auth": {"client_token": issue("admin")}}
    if path == "sys/seal-status" or path.startswith("sys/generate-root/") or path == "sys/decode-token":
        return recovery(method, path, body) if path == "sys/seal-status" else generate_root(method, path, body)
    if token in lines("old_tokens"):
        answer = old_token(path)
        if answer:
            return answer
    if token not in lines("tokens"):
        return 403, {"errors": ["permission denied"]}
    if path == "auth/token/revoke-self":
        (DIR / "tokens").write_text("".join(t + "\n" for t in lines("tokens") if t != token))
        return 204, None
    if path == "auth/token/lookup-self":
        return 200, {"data": {}}
    if path.startswith("sys/rotate/recovery/"):
        return recovery(method, path, body)
    if path.startswith(("pki/", "sys/mounts/pki")) or path.endswith("/issuer-cert-manager"):
        return pki(method, path, query, body)
    if path in ("sys/mounts", "sys/storage/raft/configuration") or path.startswith("auth/token/"):
        return operator(method, path, body)
    return kv(method, path, query, body)


class Handler(BaseHTTPRequestHandler):
    def handle_any(self) -> None:
        url, _, query = self.path.partition("?")
        path = url.removeprefix("/v1/")
        raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        method = self.command
        with (DIR / "requests").open("a") as log:
            log.write(f"{method} {path}\n")
        answer: Answer
        if path == "sys/storage/raft/snapshot":
            answer = self.snapshot(raw)
            raw = b""
        elif knob("STUB_GARBLE", method, path):
            garble = os.environ.get("STUB_GARBLE_BODY", '{"data":{"keys":["a')
            self.send_response(200)
            self.send_header("Content-Length", str(len(garble)))
            self.end_headers()
            self.wfile.write(garble.encode())
            return
        elif knob("STUB_FAIL", method, path):
            answer = int(os.environ.get("STUB_FAIL_STATUS", "500")), {"errors": ["stub failure: " + raw.decode()]}
        else:
            answer = route(method, path, query, self.headers.get("X-Vault-Token") or "", json.loads(raw) if raw else {})
        if knob("STUB_BUMP", method, path):
            folder = DIR / "kv" / path.replace("/metadata/", "/")
            (folder / str(versions(folder)[-1] + 1)).write_text("changed in between")
        if knob("STUB_PAUSE", method, path):
            (DIR / "paused").touch()
            time.sleep(float(os.environ.get("STUB_PAUSE_SECONDS", "1.5")))
        if knob("STUB_DROP", method, path):
            self.close_connection = True
            return
        status, reply = answer
        data = b"" if reply is None else json.dumps(reply).encode()
        try:
            self.send_response(status)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        except OSError:
            pass  # the client was stopped by the test

    def snapshot(self, raw: bytes) -> Answer:
        if (self.headers.get("X-Vault-Token") or "") not in lines("tokens"):
            return 403, {"errors": ["permission denied"]}
        if os.environ.get("STUB_SEAL_MISMATCH"):
            return 400, {"errors": ["could not verify hash file, possibly the snapshot is using a different autoseal key"]}
        (DIR / "restored").write_bytes(raw)
        (DIR / "old_tokens").write_text("".join(t + "\n" for t in lines("tokens")))
        (DIR / "tokens").write_text("")
        if os.environ.get("STUB_RESTORE_KV"):
            shutil.copytree(os.environ["STUB_RESTORE_KV"], DIR / "kv", dirs_exist_ok=True)
        return 204, None

    do_GET = handle_any
    do_POST = handle_any
    do_PUT = handle_any
    do_DELETE = handle_any

    def log_message(self, format: str, *args: Any) -> None:
        pass


def main() -> None:
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.load_cert_chain(os.environ["STUB_BAO_CERT_FILE"], os.environ["STUB_BAO_KEY_FILE"])
    server.socket = context.wrap_socket(server.socket, server_side=True)
    (DIR / "server.pid").write_text(str(os.getpid()))
    print(f"Forwarding from 127.0.0.1:{server.server_address[1]} -> 8200", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
