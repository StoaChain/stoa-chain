#!/usr/bin/env python3
"""
homtx -- a small Pact 5 client for the Homunculus mocknet.

Stdlib plus `cryptography` (present on both build boxes). Used by
`spv-selftest.py` and by the acceptance-matrix scenario scripts; also usable
from the command line for the everyday chores:

    homtx.py keygen  --out ~/t6-private/keys/miner.json
    homtx.py info    --node http://127.0.0.1:19948
    homtx.py heights --node http://127.0.0.1:19948
    homtx.py balance --node ... --chain 0 --account k:<pub>
    homtx.py local   --node ... --chain 0 --code '(coin.get-balance "k:...")'

SAFETY RAILS -- hard-coded on purpose, not flags
------------------------------------------------
A mock transaction must never be useful on a real network, whatever the
receiving node happens to check -- defence in depth, so no single check is
trusted. Three rules are built in:

  1. networkId "stoa" (and the old Kadena names) is refused outright, and the
     node's own /info must report the same network name we sign for;
  2. the node URL must be loopback (127.0.0.1 / localhost / ::1), unless the
     caller passes `allow_private=True` for an RFC 1918 address -- never a
     public one;
  3. TTL defaults to 600 s and is capped at 3600 s.

The fourth rule is the caller's: sign only with keys created for the mock
(`keygen`), and touch only accounts that exist on the mock alone. Keys are
written mode 0600 and belong in a private, deleted-after-use directory.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import ipaddress
import json
import os
import secrets
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from decimal import Decimal
from pathlib import Path
from typing import Any

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, ed25519

REFUSED_NETWORKS = {"stoa", "mainnet01", "testnet04", "testnet05", "development",
                    "recap-development", "fast-development"}
MAX_TTL = 3600
DEFAULT_TTL = 600

# Chainweb.Version.Stoa.GasFloor: the consensus minimum gas price (Yin engine),
# a function of the transaction's own creation time, in ANU (1e-12 STOA).
GAS_FLOOR_GENESIS = 1_771_869_600
GAS_FLOOR_MIN = 10_000
GAS_FLOOR_MAX = 1_000_000
GAS_FLOOR_INTERVAL = 10_800
ANU_PER_STOA = 10 ** 12


# --- encoding ---------------------------------------------------------------

def b64url(b: bytes, pad: bool = False) -> str:
    s = base64.urlsafe_b64encode(b).decode()
    return s if pad else s.rstrip("=")


def b64url_decode(s: str) -> bytes:
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))


class RawJSON(str):
    """JSON text embedded VERBATIM by `dumps` -- for inputs whose exact bytes
    matter (a decoder differential must not re-serialise its corpus)."""


def dumps(v: Any) -> str:
    """Compact JSON in which Decimal is a plain JSON number (never exponent
    notation, never a binary float). Pact 5 reads every JSON number as a
    decimal; integers that must stay integers go in as {"int": n}."""
    if isinstance(v, RawJSON):
        json.loads(v)          # must at least be valid JSON
        return str(v)
    if isinstance(v, Decimal):
        s = format(v, "f")
        return s if "." in s else s + ".0"
    if isinstance(v, bool):
        return "true" if v else "false"
    if v is None:
        return "null"
    if isinstance(v, int):
        return str(v)
    if isinstance(v, float):
        raise TypeError("floats are not allowed in a Pact command; use Decimal")
    if isinstance(v, str):
        return json.dumps(v, ensure_ascii=False)
    if isinstance(v, (list, tuple)):
        return "[" + ",".join(dumps(x) for x in v) + "]"
    if isinstance(v, dict):
        return "{" + ",".join(json.dumps(str(k), ensure_ascii=False) + ":" + dumps(x)
                              for k, x in v.items()) + "}"
    raise TypeError(f"cannot encode {type(v).__name__}")


def dec(x: str | int | Decimal) -> Decimal:
    return x if isinstance(x, Decimal) else Decimal(str(x))


def pact_dec(x: str | int | Decimal) -> str:
    """A decimal as Pact source text (always with a decimal point)."""
    return dumps(dec(x))


def pact_str(s: str) -> str:
    return json.dumps(s)


# --- keys -------------------------------------------------------------------

class Ed25519Key:
    scheme = "ED25519"

    def __init__(self, secret: bytes | None = None):
        self._sk = (ed25519.Ed25519PrivateKey.from_private_bytes(secret) if secret
                    else ed25519.Ed25519PrivateKey.generate())
        self.public = self._sk.public_key().public_bytes(
            serialization.Encoding.Raw, serialization.PublicFormat.Raw).hex()

    @property
    def pub(self) -> str:
        return self.public

    @property
    def account(self) -> str:
        return "k:" + self.public

    def keyset(self, pred: str = "keys-all") -> dict:
        return {"keys": [self.public], "pred": pred}

    def sign(self, hash_bytes: bytes, hash_text: str) -> dict:
        return {"sig": self._sk.sign(hash_bytes).hex()}

    def to_json(self) -> dict:
        raw = self._sk.private_bytes(serialization.Encoding.Raw,
                                     serialization.PrivateFormat.Raw,
                                     serialization.NoEncryption())
        return {"scheme": self.scheme, "public": self.public, "secret": raw.hex()}


class WebAuthnP256Key:
    """A software WebAuthn credential (ES256 / P-256), the same construction as
    pact's own `signWebauthn`: signature over authenticatorData || SHA-256(
    clientDataJSON), clientDataJSON = {"challenge": <command hash>}."""
    scheme = "WebAuthn"
    # rpIdHash(32) | flags UP+UV | signCount = 1 -- the shape of a real assertion
    AUTH_DATA = bytes([0x49]) * 32 + bytes([0x05, 0, 0, 0, 1])

    def __init__(self, secret: bytes | None = None):
        self._sk = (ec.derive_private_key(int.from_bytes(secret, "big"), ec.SECP256R1())
                    if secret else ec.generate_private_key(ec.SECP256R1()))
        nums = self._sk.public_key().public_numbers()
        x, y = nums.x.to_bytes(32, "big"), nums.y.to_bytes(32, "big")
        # COSE_Key, EC2: {1: 2 (kty EC2), 3: -7 (ES256), -1: 1 (P-256), -2: x, -3: y}
        cose = bytes.fromhex("a501020326200121") + bytes([0x58, 0x20]) + x \
            + bytes([0x22, 0x58, 0x20]) + y
        self.cose_hex = cose.hex()
        self.public = "WEBAUTHN-" + self.cose_hex

    @property
    def pub(self) -> str:
        return self.public

    def keyset(self, pred: str = "keys-all") -> dict:
        return {"keys": [self.public], "pred": pred}

    def sign(self, hash_bytes: bytes, hash_text: str) -> dict:
        client_data = dumps({"challenge": hash_text}).encode()
        payload = self.AUTH_DATA + hashlib.sha256(client_data).digest()
        der = self._sk.sign(payload, ec.ECDSA(hashes.SHA256()))
        sig = {"authenticatorData": base64.b64encode(self.AUTH_DATA).decode(),
               "clientDataJSON": b64url(client_data, pad=True),
               "signature": base64.b64encode(der).decode()}
        return {"sig": dumps(sig)}

    def to_json(self) -> dict:
        d = self._sk.private_numbers().private_value.to_bytes(32, "big")
        return {"scheme": self.scheme, "public": self.public, "secret": d.hex()}


def save_key(key: Ed25519Key | WebAuthnP256Key, path: str | Path) -> Path:
    p = Path(path).expanduser()
    p.parent.mkdir(parents=True, exist_ok=True)
    os.chmod(p.parent, 0o700)
    fd = os.open(p, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as fh:
        json.dump(key.to_json(), fh)
    return p


def load_key(path: str | Path) -> Ed25519Key | WebAuthnP256Key:
    j = json.loads(Path(path).expanduser().read_text())
    secret = bytes.fromhex(j["secret"])
    k: Ed25519Key | WebAuthnP256Key = (WebAuthnP256Key(secret) if j["scheme"] == "WebAuthn"
                                       else Ed25519Key(secret))
    if k.public != j["public"]:
        raise ValueError(f"{path}: public key does not match the secret")
    return k


# --- commands ---------------------------------------------------------------

def cap(name: str, *args: Any) -> dict:
    return {"name": name, "args": list(args)}


def signer(pub: str, caps: list[dict] | tuple = (), scheme: str | None = None,
           addr: str | None = None) -> dict:
    s: dict[str, Any] = {"pubKey": pub}
    if scheme:
        s["scheme"] = scheme
    if addr is not None:
        s["addr"] = addr
    s["clist"] = list(caps)
    return s


def min_gas_price_anu(creation_time: int) -> int:
    return min(GAS_FLOOR_MAX, GAS_FLOOR_MIN + (creation_time - GAS_FLOOR_GENESIS) // GAS_FLOOR_INTERVAL)


def gas_price_for(creation_time: int, margin_anu: int = 100) -> Decimal:
    anu = min_gas_price_anu(creation_time) + margin_anu
    return (Decimal(anu) / Decimal(ANU_PER_STOA)).quantize(Decimal("0.000000000001"))


def meta(chain: str | int, sender: str, gas_limit: int = 3000,
         gas_price: Decimal | None = None, ttl: int = DEFAULT_TTL,
         creation_time: int | None = None) -> dict:
    if not 1 <= ttl <= MAX_TTL:
        raise ValueError(f"ttl {ttl} outside 1..{MAX_TTL}")
    ct = int(time.time()) - 15 if creation_time is None else creation_time
    gp = gas_price if gas_price is not None else gas_price_for(ct)
    return {"chainId": str(chain), "sender": sender, "gasLimit": gas_limit,
            "gasPrice": gp, "ttl": ttl, "creationTime": ct}


def check_network(network: str) -> None:
    if network in REFUSED_NETWORKS:
        raise SystemExit(f"homtx: refusing to sign for networkId {network!r} -- a mock "
                         f"transaction must never be valid on a real network")


def exec_payload(code: str, data: dict | None, signers: list[dict], meta_: dict,
                 network: str, nonce: str | None = None,
                 verifiers: list[dict] | None = None) -> dict:
    check_network(network)
    p: dict[str, Any] = {
        "networkId": network,
        "payload": {"exec": {"code": code, "data": data or {}}},
        "signers": signers,
        "meta": meta_,
        "nonce": nonce or f"homtx-{secrets.token_hex(8)}",
    }
    if verifiers:
        p["verifiers"] = verifiers
    return p


def cont_payload(pact_id: str, step: int, rollback: bool, data: dict | None,
                 proof: str | None, signers: list[dict], meta_: dict, network: str,
                 nonce: str | None = None) -> dict:
    check_network(network)
    return {
        "networkId": network,
        "payload": {"cont": {"pactId": pact_id, "step": step, "rollback": rollback,
                             "data": data or {}, "proof": proof}},
        "signers": signers,
        "meta": meta_,
        "nonce": nonce or f"homtx-{secrets.token_hex(8)}",
    }


def finalize(payload: dict, keys: list) -> dict:
    """Serialise, hash (Blake2b-256) and sign. `keys[i]` signs for signer i
    (pass None for a signer that deliberately carries no signature)."""
    if len(keys) != len(payload["signers"]):
        raise ValueError("one key (or None) per signer, in signer order")
    cmd = dumps(payload)
    h = hashlib.blake2b(cmd.encode(), digest_size=32).digest()
    ht = b64url(h)
    sigs = [k.sign(h, ht) if k is not None else {"sig": None} for k in keys]
    return {"hash": ht, "sigs": sigs, "cmd": cmd}


# --- the node ---------------------------------------------------------------

class NodeError(Exception):
    def __init__(self, status: int, body: str, url: str):
        super().__init__(f"HTTP {status} from {url}: {body[:400]}")
        self.status, self.body, self.url = status, body, url


class Node:
    def __init__(self, url: str, network: str = "homunculus", allow_private: bool = False,
                 check_info: bool = True, timeout: float = 30.0):
        check_network(network)
        u = urllib.parse.urlparse(url)
        host = u.hostname or ""
        if host != "localhost":
            try:
                ip = ipaddress.ip_address(host)
            except ValueError:
                raise SystemExit(f"homtx: node host {host!r} must be an IP or localhost")
            if not (ip.is_loopback or (allow_private and ip.is_private)):
                raise SystemExit(f"homtx: refusing non-loopback node {url}")
        self.url = url.rstrip("/")
        self.network = network
        self.timeout = timeout
        self.base = f"{self.url}/chainweb/0.0/{network}"
        if check_info:
            info = self.info()
            if info.get("nodeVersion") != network:
                raise SystemExit(f"homtx: {url} runs network {info.get('nodeVersion')!r}, "
                                 f"not {network!r}")

    def _req(self, method: str, url: str, body: Any = None, raw: bool = False) -> Any:
        data = None
        headers = {"Accept": "application/json"}
        if body is not None:
            data = (body if isinstance(body, str) else dumps(body)).encode()
            headers["Content-Type"] = "application/json"
        req = urllib.request.Request(url, data=data, method=method, headers=headers)
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as r:
                txt = r.read().decode()
        except urllib.error.HTTPError as e:
            raise NodeError(e.code, e.read().decode(errors="replace"), url) from None
        return txt if raw else (json.loads(txt) if txt else None)

    def info(self) -> dict:
        return self._req("GET", f"{self.url}/info")

    def cut(self) -> dict:
        return self._req("GET", f"{self.base}/cut")

    def heights(self) -> dict[int, int]:
        return {int(c): v["height"] for c, v in self.cut()["hashes"].items()}

    def pact(self, chain: str | int, ep: str) -> str:
        return f"{self.base}/chain/{chain}/pact/api/v1/{ep}"

    def send(self, chain: str | int, cmds: list[dict]) -> list[str]:
        return self._req("POST", self.pact(chain, "send"), {"cmds": cmds})["requestKeys"]

    def local(self, chain: str | int, cmd: dict, preflight: bool = False,
              sig_verification: bool = True) -> dict:
        q = []
        if preflight:
            q.append("preflight=true")
        if not sig_verification:
            q.append("signatureVerification=false")
        url = self.pact(chain, "local") + (("?" + "&".join(q)) if q else "")
        return self._req("POST", url, cmd)

    def poll(self, chain: str | int, rks: list[str]) -> dict:
        return self._req("POST", self.pact(chain, "poll"), {"requestKeys": rks})

    def wait(self, chain: str | int, rk: str, timeout: float = 300, every: float = 3) -> dict:
        end = time.time() + timeout
        while time.time() < end:
            r = self.poll(chain, [rk])
            if rk in r:
                return r[rk]
            time.sleep(every)
        raise TimeoutError(f"no result for {rk} on chain {chain} after {timeout}s")

    def spv(self, chain: str | int, rk: str, target: str | int) -> str:
        url = f"{self.base}/chain/{chain}/pact/spv"
        return self._req("POST", url, {"requestKey": rk, "targetChainId": str(target)})

    def spv_wait(self, chain: str | int, rk: str, target: str | int,
                 timeout: float = 600, every: float = 5) -> str:
        """The proof exists once the target chain's history includes the source
        block; until then the node answers 400 'SPV target not reachable'."""
        end, last = time.time() + timeout, ""
        while time.time() < end:
            try:
                return self.spv(chain, rk, target)
            except NodeError as e:
                last = e.body
                if e.status != 400:
                    raise
            time.sleep(every)
        raise TimeoutError(f"no SPV proof for {rk} {chain}->{target} after {timeout}s: {last}")

    # convenience -----------------------------------------------------------

    def read(self, chain: str | int, code: str, data: dict | None = None) -> Any:
        """A /local read: no signers, no gas payer, nothing mined."""
        p = exec_payload(code, data, [], meta(chain, "", gas_limit=150000), self.network)
        r = self.local(chain, finalize(p, []))
        res = r.get("result", {})
        if res.get("status") != "success":
            raise RuntimeError(f"local read failed on chain {chain}: {res.get('error')}")
        return res.get("data")

    def balance(self, chain: str | int, account: str) -> Decimal | None:
        """None when the account does not exist on that chain."""
        try:
            v = self.read(chain, f"(coin.get-balance {pact_str(account)})")
        except RuntimeError:
            return None
        return parse_decimal(v)

    def wait_height(self, chain: str | int, h: int, timeout: float = 3600, every: float = 10) -> int:
        end = time.time() + timeout
        while time.time() < end:
            cur = self.heights()[int(chain)]
            if cur >= h:
                return cur
            time.sleep(every)
        raise TimeoutError(f"chain {chain} did not reach {h} in {timeout}s")


def parse_decimal(v: Any) -> Decimal:
    if isinstance(v, dict) and "decimal" in v:
        return Decimal(str(v["decimal"]))
    if isinstance(v, dict) and "int" in v:
        return Decimal(int(v["int"]))
    return Decimal(str(v))


def result_ok(r: dict) -> bool:
    return r.get("result", {}).get("status") == "success"


def result_error(r: dict) -> str:
    e = r.get("result", {}).get("error")
    return json.dumps(e) if not isinstance(e, str) else e


def mined_height(r: dict) -> int | None:
    md = r.get("metaData") or {}
    return md.get("blockHeight")


# --- cli --------------------------------------------------------------------

def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    g = sub.add_parser("keygen", help="create a mock-only key (mode 0600)")
    g.add_argument("--out", required=True)
    g.add_argument("--scheme", choices=["ED25519", "WebAuthn"], default="ED25519")
    for name in ("info", "heights", "balance", "local"):
        s = sub.add_parser(name)
        s.add_argument("--node", required=True)
        s.add_argument("--network", default="homunculus")
        if name in ("balance", "local"):
            s.add_argument("--chain", required=True)
        if name == "balance":
            s.add_argument("--account", required=True)
        if name == "local":
            s.add_argument("--code", required=True)
    a = ap.parse_args()

    if a.cmd == "keygen":
        k = WebAuthnP256Key() if a.scheme == "WebAuthn" else Ed25519Key()
        p = save_key(k, a.out)
        print(json.dumps({"file": str(p), "scheme": k.scheme, "public": k.public}))
        return 0
    node = Node(a.node, a.network)
    if a.cmd == "info":
        print(json.dumps(node.info(), indent=2))
    elif a.cmd == "heights":
        h = node.heights()
        print(" ".join(f"{c}:{h[c]}" for c in sorted(h)), f" min {min(h.values())} max {max(h.values())}")
    elif a.cmd == "balance":
        print(node.balance(a.chain, a.account))
    elif a.cmd == "local":
        print(json.dumps(node.read(a.chain, a.code), indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
