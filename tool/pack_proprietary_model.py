#!/usr/bin/env python3
"""Package & obfuscate a proprietary model into a signed `.pmllm` container.

Applies ONLY to special proprietary sideloaded models:
- Generates/uses an ECDSA P-256 publisher signing key (`SHA256withECDSA`)
- Applies per-chunk bit-rotation + keyed SHA-256 stream obfuscation (zero raw
  GGUF/FlatBuffer/ZIP headers remain on disk)
- Encrypts each 4 MiB chunk with AES-256-GCM using a derived per-chunk key
- Wraps the 256-bit transport DEK with PBKDF2-HMAC-SHA256 + AES-256-GCM (the
  Android app immediately re-wraps it into a non-exportable AndroidKeyStore key
  on import after verifying the publisher signature & device attestation policy)
"""

from __future__ import annotations

import argparse
import base64
import ctypes
import ctypes.util
import hashlib
import json
import os
import re
import struct
import subprocess
import tempfile
import time
from pathlib import Path

MAGIC = b"PMLLM\x01"
DEFAULT_PASSPHRASE = "pmllm-dev-provisioning-key"
DEFAULT_CHUNK_SIZE = 4 * 1024 * 1024
MAX_CHUNK_SIZE = 64 * 1024 * 1024 - 16
MAX_MANIFEST_BYTES = 1024 * 1024
MAX_SIG_BYTES = 256
MODEL_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,64}$")
EVP_CTRL_GCM_SET_IVLEN = 0x9
EVP_CTRL_GCM_GET_TAG = 0x10
EVP_CTRL_GCM_SET_TAG = 0x11

_crypto = ctypes.CDLL(ctypes.util.find_library("crypto") or "libcrypto.so.3")
_crypto.EVP_CIPHER_CTX_new.restype = ctypes.c_void_p
_crypto.EVP_CIPHER_CTX_free.argtypes = [ctypes.c_void_p]
_crypto.EVP_aes_256_gcm.restype = ctypes.c_void_p
_crypto.EVP_EncryptInit_ex.argtypes = [
    ctypes.c_void_p,
    ctypes.c_void_p,
    ctypes.c_void_p,
    ctypes.c_char_p,
    ctypes.c_char_p,
]
_crypto.EVP_DecryptInit_ex.argtypes = [
    ctypes.c_void_p,
    ctypes.c_void_p,
    ctypes.c_void_p,
    ctypes.c_char_p,
    ctypes.c_char_p,
]
_crypto.EVP_CIPHER_CTX_ctrl.argtypes = [
    ctypes.c_void_p,
    ctypes.c_int,
    ctypes.c_int,
    ctypes.c_void_p,
]
_crypto.EVP_EncryptUpdate.argtypes = [
    ctypes.c_void_p,
    ctypes.c_char_p,
    ctypes.POINTER(ctypes.c_int),
    ctypes.c_char_p,
    ctypes.c_int,
]
_crypto.EVP_DecryptUpdate.argtypes = [
    ctypes.c_void_p,
    ctypes.c_char_p,
    ctypes.POINTER(ctypes.c_int),
    ctypes.c_char_p,
    ctypes.c_int,
]
_crypto.EVP_EncryptFinal_ex.argtypes = [
    ctypes.c_void_p,
    ctypes.c_char_p,
    ctypes.POINTER(ctypes.c_int),
]
_crypto.EVP_DecryptFinal_ex.argtypes = [
    ctypes.c_void_p,
    ctypes.c_char_p,
    ctypes.POINTER(ctypes.c_int),
]


def _validate_gcm_inputs(key: bytes, iv: bytes, payload_len: int) -> None:
    if len(key) != 32:
        raise ValueError(f"AES-256-GCM key must be 32 bytes (got {len(key)})")
    if len(iv) != 12:
        raise ValueError(f"AES-256-GCM IV must be 12 bytes (got {len(iv)})")
    if payload_len > 0x7FFFFFFF - 16:
        raise ValueError("Payload exceeds OpenSSL EVP int32 length limit")


def aes_gcm_encrypt(key: bytes, iv: bytes, plaintext: bytes) -> bytes:
    _validate_gcm_inputs(key, iv, len(plaintext))
    ctx = _crypto.EVP_CIPHER_CTX_new()
    if not ctx:
        raise RuntimeError("EVP_CIPHER_CTX_new failed")
    try:
        cipher = _crypto.EVP_aes_256_gcm()
        if _crypto.EVP_EncryptInit_ex(ctx, cipher, None, None, None) != 1:
            raise RuntimeError("EVP_EncryptInit_ex failed")
        if _crypto.EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_IVLEN, len(iv), None) != 1:
            raise RuntimeError("EVP_CTRL_GCM_SET_IVLEN failed")
        if _crypto.EVP_EncryptInit_ex(ctx, None, None, key, iv) != 1:
            raise RuntimeError("EVP_EncryptInit_ex key/iv failed")
        out = ctypes.create_string_buffer(len(plaintext) + 16)
        out_len = ctypes.c_int(0)
        if plaintext and _crypto.EVP_EncryptUpdate(ctx, out, ctypes.byref(out_len), plaintext, len(plaintext)) != 1:
            raise RuntimeError("EVP_EncryptUpdate failed")
        fin_len = ctypes.c_int(0)
        fin = ctypes.create_string_buffer(16)
        if _crypto.EVP_EncryptFinal_ex(ctx, fin, ctypes.byref(fin_len)) != 1:
            raise RuntimeError("EVP_EncryptFinal_ex failed")
        tag = ctypes.create_string_buffer(16)
        if _crypto.EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_GET_TAG, 16, tag) != 1:
            raise RuntimeError("EVP_CTRL_GCM_GET_TAG failed")
        return out.raw[: out_len.value] + fin.raw[: fin_len.value] + tag.raw
    finally:
        _crypto.EVP_CIPHER_CTX_free(ctx)


def aes_gcm_decrypt(key: bytes, iv: bytes, ciphertext_with_tag: bytes) -> bytes:
    if len(ciphertext_with_tag) < 16:
        raise ValueError("Ciphertext too short")
    ct, tag = ciphertext_with_tag[:-16], ciphertext_with_tag[-16:]
    _validate_gcm_inputs(key, iv, len(ct))
    ctx = _crypto.EVP_CIPHER_CTX_new()
    if not ctx:
        raise RuntimeError("EVP_CIPHER_CTX_new failed")
    try:
        cipher = _crypto.EVP_aes_256_gcm()
        if _crypto.EVP_DecryptInit_ex(ctx, cipher, None, None, None) != 1:
            raise RuntimeError("EVP_DecryptInit_ex failed")
        if _crypto.EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_IVLEN, len(iv), None) != 1:
            raise RuntimeError("EVP_CTRL_GCM_SET_IVLEN failed")
        if _crypto.EVP_DecryptInit_ex(ctx, None, None, key, iv) != 1:
            raise RuntimeError("EVP_DecryptInit_ex key/iv failed")
        out = ctypes.create_string_buffer(len(ct) + 16)
        out_len = ctypes.c_int(0)
        if ct and _crypto.EVP_DecryptUpdate(ctx, out, ctypes.byref(out_len), ct, len(ct)) != 1:
            raise RuntimeError("EVP_DecryptUpdate failed")
        tag_buf = ctypes.create_string_buffer(tag, 16)
        if _crypto.EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_TAG, 16, tag_buf) != 1:
            raise RuntimeError("EVP_CTRL_GCM_SET_TAG failed")
        fin_len = ctypes.c_int(0)
        fin = ctypes.create_string_buffer(16)
        if _crypto.EVP_DecryptFinal_ex(ctx, fin, ctypes.byref(fin_len)) != 1:
            raise ValueError("AES-GCM authentication tag mismatch")
        return out.raw[: out_len.value] + fin.raw[: fin_len.value]
    finally:
        _crypto.EVP_CIPHER_CTX_free(ctx)


def derive_chunk_key(dek: bytes, index: int, salt: bytes) -> bytes:
    h = hashlib.sha256()
    h.update(dek)
    h.update(salt)
    h.update(struct.pack(">I", index))
    h.update(b"pmllm-chunk-key-v1")
    return h.digest()


def _obf_mask(index: int, salt: bytes) -> bytes:
    h = hashlib.sha256()
    h.update(salt)
    h.update(struct.pack(">I", index))
    h.update(b"pmllm-obf-v1")
    return h.digest()


_ROL3 = bytes((((b << 3) | (b >> 5)) & 0xFF) for b in range(256))
_ROR3 = bytes((((b >> 3) | (b << 5)) & 0xFF) for b in range(256))
_XOR_SLICE_BYTES = 65_536  # Multiple of 32 bytes; keeps peak transient memory < 256 KiB.


def _xor_with_mask_32(data: bytes, mask: bytes) -> bytearray:
    n = len(data)
    out = bytearray(n)
    tiled_slice = mask * (_XOR_SLICE_BYTES // 32)
    tiled_int = int.from_bytes(tiled_slice, "little")
    pos = 0
    while pos + _XOR_SLICE_BYTES <= n:
        val = int.from_bytes(data[pos : pos + _XOR_SLICE_BYTES], "little") ^ tiled_int
        out[pos : pos + _XOR_SLICE_BYTES] = val.to_bytes(_XOR_SLICE_BYTES, "little")
        pos += _XOR_SLICE_BYTES
    rem = n - pos
    full_rem = (rem // 32) * 32
    if full_rem:
        rem_mask = mask * (full_rem // 32)
        val = int.from_bytes(data[pos : pos + full_rem], "little") ^ int.from_bytes(rem_mask, "little")
        out[pos : pos + full_rem] = val.to_bytes(full_rem, "little")
        pos += full_rem
    for i in range(pos, n):
        out[i] = data[i] ^ mask[i & 31]
    return out


def obfuscate_chunk(data: bytes, index: int, salt: bytes) -> bytes:
    mask = _obf_mask(index, salt)
    rotated = data.translate(_ROL3)
    return bytes(_xor_with_mask_32(rotated, mask))


def deobfuscate_chunk(data: bytes, index: int, salt: bytes) -> bytes:
    mask = _obf_mask(index, salt)
    return bytes(_xor_with_mask_32(data, mask)).translate(_ROR3)


def _create_private_key_file(priv: Path) -> None:
    priv.parent.mkdir(parents=True, exist_ok=True)
    key_pem = subprocess.run(
        ["openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout"],
        check=True,
        capture_output=True,
    ).stdout
    fd = os.open(priv, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        os.write(fd, key_pem)
    finally:
        os.close(fd)


def generate_or_load_ec_key(key_path: Path | None) -> tuple[Path, bytes, tempfile.TemporaryDirectory | None]:
    temp_dir = None
    if key_path is None:
        temp_dir = tempfile.TemporaryDirectory(prefix="pmllm_key_")
        priv = Path(temp_dir.name) / "publisher_ec.pem"
        _create_private_key_file(priv)
    else:
        priv = key_path
        if not priv.exists():
            _create_private_key_file(priv)
    pub_der = subprocess.run(
        ["openssl", "pkey", "-in", str(priv), "-pubout", "-outform", "DER"],
        check=True,
        capture_output=True,
    ).stdout
    return priv, pub_der, temp_dir


def sign_manifest(priv_pem: Path, manifest_bytes: bytes) -> bytes:
    return subprocess.run(
        ["openssl", "dgst", "-sha256", "-sign", str(priv_pem)],
        input=manifest_bytes,
        check=True,
        capture_output=True,
    ).stdout


def _resolve_passphrase(args: argparse.Namespace) -> str:
    if args.passphrase_file:
        return Path(args.passphrase_file).read_text(encoding="utf-8").strip()
    if args.passphrase is not None:
        return args.passphrase
    env_pw = os.environ.get("PMLLM_PASSPHRASE")
    if env_pw:
        return env_pw
    return DEFAULT_PASSPHRASE


def _read_exact(f, length: int, label: str) -> bytes:
    data = f.read(length)
    if len(data) != length:
        raise ValueError(f"Truncated {label}: expected {length} bytes, got {len(data)}")
    return data


def pack(args: argparse.Namespace) -> None:
    src = Path(args.input)
    out_path = Path(args.output)
    plain_bytes = src.stat().st_size
    chunk_size = args.chunk_size
    if chunk_size <= 0 or chunk_size > MAX_CHUNK_SIZE:
        raise ValueError(f"chunk_size must be in 1..{MAX_CHUNK_SIZE} (got {chunk_size})")
    if plain_bytes <= 0:
        raise ValueError("Source model file is empty")
    chunk_count = (plain_bytes + chunk_size - 1) // chunk_size
    passphrase = _resolve_passphrase(args)

    # Pass 1: compute plaintext SHA-256.
    h = hashlib.sha256()
    with src.open("rb") as f:
        while buf := f.read(1024 * 1024):
            h.update(buf)
    plain_sha = h.hexdigest()

    model_id = args.id or f"prop_{plain_sha[:12]}"
    if not MODEL_ID_RE.match(model_id):
        raise ValueError(f"Invalid model ID '{model_id}': must match {MODEL_ID_RE.pattern}")

    dek = os.urandom(32)
    obf_salt = os.urandom(32)
    dek_salt = os.urandom(16)
    dek_iv = os.urandom(12)
    kek = hashlib.pbkdf2_hmac("sha256", passphrase.encode("utf-8"), dek_salt, 100_000, dklen=32)
    wrapped_dek = aes_gcm_encrypt(kek, dek_iv, dek)

    priv_pem, pub_der, temp_dir = generate_or_load_ec_key(Path(args.key) if args.key else None)
    tmp_out = out_path.with_suffix(out_path.suffix + ".tmp")
    try:
        manifest = {
            "version": 1,
            "id": model_id,
            "label": args.label or src.stem,
            "format": args.format,
            "family": args.family,
            "policy": args.policy,
            "plainBytes": plain_bytes,
            "plainSha256": plain_sha,
            "chunkSize": chunk_size,
            "chunkCount": chunk_count,
            "obfuscationSalt": base64.b64encode(obf_salt).decode("ascii"),
            "dekWrapMode": "pbkdf2_aesgcm",
            "wrappedDek": base64.b64encode(wrapped_dek).decode("ascii"),
            "dekSalt": base64.b64encode(dek_salt).decode("ascii"),
            "dekIv": base64.b64encode(dek_iv).decode("ascii"),
            "publisherPubKeySpki": base64.b64encode(pub_der).decode("ascii"),
            "expectedSigningCert": args.signing_cert or "",
            "expiresAtMs": (int(time.time() * 1000) + int(args.expires_days * 86400 * 1000)) if args.expires_days else 0,
            "embeddedVision": args.embedded_vision,
            "embeddedAudio": args.embedded_audio,
            "supportsMtp": args.supports_mtp,
        }
        manifest_bytes = json.dumps(manifest, separators=(",", ":"), sort_keys=True).encode("utf-8")
        sig_der = sign_manifest(priv_pem, manifest_bytes)

        out_path.parent.mkdir(parents=True, exist_ok=True)
        with src.open("rb") as fin, tmp_out.open("wb") as fout:
            fout.write(MAGIC)
            fout.write(struct.pack(">I", len(manifest_bytes)))
            fout.write(manifest_bytes)
            fout.write(struct.pack(">H", len(sig_der)))
            fout.write(sig_der)
            for idx in range(chunk_count):
                raw_chunk = fin.read(chunk_size)
                obf = obfuscate_chunk(raw_chunk, idx, obf_salt)
                ckey = derive_chunk_key(dek, idx, obf_salt)
                civ = os.urandom(12)
                ct = aes_gcm_encrypt(ckey, civ, obf)
                fout.write(struct.pack(">I", len(ct)))
                fout.write(civ)
                fout.write(ct)
        os.replace(tmp_out, out_path)
    except Exception:
        tmp_out.unlink(missing_ok=True)
        raise
    finally:
        if temp_dir is not None:
            temp_dir.cleanup()

    pub_b64 = base64.b64encode(pub_der).decode("ascii")
    print(f"Packed proprietary model -> {out_path}")
    print(f"  id={model_id} format={args.format} family={args.family} policy={args.policy}")
    print(f"  plainBytes={plain_bytes} plainSha256={plain_sha} chunks={chunk_count}")
    print(f"  publisherPubKeySpki={pub_b64}")


def verify(path: Path, passphrase: str, expected_pubkey_spki: str | None = None) -> None:
    with path.open("rb") as f:
        magic = _read_exact(f, 6, "magic header")
        if magic != MAGIC:
            raise ValueError(f"Bad magic: {magic!r}")
        mlen = struct.unpack(">I", _read_exact(f, 4, "manifest length"))[0]
        if mlen <= 0 or mlen > MAX_MANIFEST_BYTES:
            raise ValueError(f"Invalid manifest length: {mlen}")
        manifest_bytes = _read_exact(f, mlen, "manifest")
        slen = struct.unpack(">H", _read_exact(f, 2, "signature length"))[0]
        if slen <= 0 or slen > MAX_SIG_BYTES:
            raise ValueError(f"Invalid signature length: {slen}")
        sig_der = _read_exact(f, slen, "signature")
        manifest = json.loads(manifest_bytes.decode("utf-8"))

        if manifest.get("version") != 1:
            raise ValueError(f"Unsupported container version: {manifest.get('version')}")
        model_id = manifest.get("id", "")
        if not MODEL_ID_RE.match(model_id):
            raise ValueError(f"Invalid model ID in manifest: {model_id!r}")
        expires_at = int(manifest.get("expiresAtMs") or 0)
        if expires_at > 0 and int(time.time() * 1000) > expires_at:
            raise ValueError("Proprietary container license has expired")

        pub_b64 = manifest["publisherPubKeySpki"]
        if expected_pubkey_spki is not None and pub_b64.strip() != expected_pubkey_spki.strip():
            raise ValueError("Publisher public key does not match pinned --pubkey")

        # Verify ECDSA P-256 signature via openssl.
        with tempfile.TemporaryDirectory() as td:
            pub_p = Path(td) / "pub.der"
            sig_p = Path(td) / "sig.der"
            pub_p.write_bytes(base64.b64decode(pub_b64))
            sig_p.write_bytes(sig_der)
            subprocess.run(
                ["openssl", "dgst", "-sha256", "-verify", str(pub_p), "-keyform", "DER", "-signature", str(sig_p)],
                input=manifest_bytes,
                check=True,
                capture_output=True,
            )

        kek = hashlib.pbkdf2_hmac(
            "sha256",
            passphrase.encode("utf-8"),
            base64.b64decode(manifest["dekSalt"]),
            100_000,
            dklen=32,
        )
        dek = aes_gcm_decrypt(
            kek,
            base64.b64decode(manifest["dekIv"]),
            base64.b64decode(manifest["wrappedDek"]),
        )
        obf_salt = base64.b64decode(manifest["obfuscationSalt"])
        if len(obf_salt) != 32:
            raise ValueError("Invalid obfuscationSalt length")
        chunk_count = int(manifest["chunkCount"])
        if chunk_count <= 0:
            raise ValueError("Invalid chunkCount")
        h = hashlib.sha256()
        total = 0
        for idx in range(chunk_count):
            clen = struct.unpack(">I", _read_exact(f, 4, f"chunk {idx} length"))[0]
            if clen <= 16 or clen > MAX_CHUNK_SIZE + 16:
                raise ValueError(f"Invalid chunk {idx} length: {clen}")
            civ = _read_exact(f, 12, f"chunk {idx} iv")
            ct = _read_exact(f, clen, f"chunk {idx} ciphertext")
            ckey = derive_chunk_key(dek, idx, obf_salt)
            obf = aes_gcm_decrypt(ckey, civ, ct)
            plain = deobfuscate_chunk(obf, idx, obf_salt)
            h.update(plain)
            total += len(plain)
        trailing = f.read(1)
        if trailing:
            raise ValueError("Unexpected trailing bytes after final chunk")
        if total != manifest["plainBytes"]:
            raise ValueError(f"Size mismatch: {total} != {manifest['plainBytes']}")
        if h.hexdigest() != manifest["plainSha256"]:
            raise ValueError("SHA-256 mismatch!")
        # Verify the container starts cleanly with PMLLM magic rather than plaintext GGUF/TFL3.
        payload_start = 6 + 4 + mlen + 2 + slen
        f.seek(payload_start + 16)
        first_ct_bytes = f.read(8)
        if first_ct_bytes.startswith(b"GGUF") or first_ct_bytes[4:8] == b"TFL3":
            raise ValueError("Leaked plaintext model header at chunk 0!")
        print(f"Verified OK: id={manifest['id']} bytes={total} sha256={h.hexdigest()[:16]}...")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("pack", help="Pack a model file into a signed obfuscated .pmllm container")
    p.add_argument("input", help="Source model file (.gguf, .litertlm, .pte)")
    p.add_argument("output", help="Destination .pmllm container path")
    p.add_argument("--id", help="Model ID (default: prop_<sha12>)")
    p.add_argument("--label", help="Display label")
    p.add_argument("--format", default="gguf", choices=["gguf", "liteRtLm", "pte"])
    p.add_argument("--family", default="general")
    p.add_argument("--policy", default="standardDevice", choices=["strictHardware", "standardDevice", "auditOnly"])
    p.add_argument("--passphrase", default=None, help="Provisioning passphrase (prefer PMLLM_PASSPHRASE env or --passphrase-file)")
    p.add_argument("--passphrase-file", default=None, help="Path to file containing provisioning passphrase")
    p.add_argument("--key", help="Publisher ECDSA P-256 PEM private key (auto-generated with 0600 if omitted)")
    p.add_argument("--signing-cert", default="", help="Optional expected Android APK signing cert SHA-256")
    p.add_argument("--expires-days", type=float, default=0, help="Optional license expiration in days from now (0 = never)")
    p.add_argument("--chunk-size", type=int, default=DEFAULT_CHUNK_SIZE)
    p.add_argument("--embedded-vision", action="store_true")
    p.add_argument("--embedded-audio", action="store_true")
    p.add_argument("--supports-mtp", action="store_true")

    v = sub.add_parser("verify", help="Verify signature, decryption, de-obfuscation, and container integrity")
    v.add_argument("container", help="Path to .pmllm container")
    v.add_argument("--passphrase", default=None, help="Provisioning passphrase (prefer PMLLM_PASSPHRASE env or --passphrase-file)")
    v.add_argument("--passphrase-file", default=None, help="Path to file containing provisioning passphrase")
    v.add_argument("--pubkey", default=None, help="Expected pinned publisher SPKI public key (base64)")

    args = parser.parse_args()
    if args.cmd == "pack":
        pack(args)
    else:
        verify(Path(args.container), _resolve_passphrase(args), expected_pubkey_spki=args.pubkey)


if __name__ == "__main__":
    main()
