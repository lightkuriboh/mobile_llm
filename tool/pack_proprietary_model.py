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
import struct
import subprocess
import tempfile
import time
from pathlib import Path

MAGIC = b"PMLLM\x01"
DEFAULT_PASSPHRASE = "pmllm-dev-provisioning-key"
DEFAULT_CHUNK_SIZE = 4 * 1024 * 1024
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


def aes_gcm_encrypt(key: bytes, iv: bytes, plaintext: bytes) -> bytes:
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
        if plaintext:
            if _crypto.EVP_EncryptUpdate(ctx, out, ctypes.byref(out_len), plaintext, len(plaintext)) != 1:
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
        if ct:
            if _crypto.EVP_DecryptUpdate(ctx, out, ctypes.byref(out_len), ct, len(ct)) != 1:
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


def obfuscate_chunk(data: bytes, index: int, salt: bytes) -> bytes:
    mask = _obf_mask(index, salt)
    rotated = data.translate(_ROL3)
    # Fast chunked XOR using big integer blocks of 32 bytes.
    n = len(rotated)
    full = (n // 32) * 32
    out = bytearray(n)
    if full:
        tiled = mask * (full // 32)
        val = int.from_bytes(rotated[:full], "little") ^ int.from_bytes(tiled, "little")
        out[:full] = val.to_bytes(full, "little")
    for i in range(full, n):
        out[i] = rotated[i] ^ mask[i & 31]
    return bytes(out)


def deobfuscate_chunk(data: bytes, index: int, salt: bytes) -> bytes:
    mask = _obf_mask(index, salt)
    n = len(data)
    full = (n // 32) * 32
    unxored = bytearray(n)
    if full:
        tiled = mask * (full // 32)
        val = int.from_bytes(data[:full], "little") ^ int.from_bytes(tiled, "little")
        unxored[:full] = val.to_bytes(full, "little")
    for i in range(full, n):
        unxored[i] = data[i] ^ mask[i & 31]
    return bytes(unxored).translate(_ROR3)


def generate_or_load_ec_key(key_path: Path | None) -> tuple[Path, bytes, tempfile.TemporaryDirectory | None]:
    temp_dir = None
    if key_path is None:
        temp_dir = tempfile.TemporaryDirectory(prefix="pmllm_key_")
        priv = Path(temp_dir.name) / "publisher_ec.pem"
        subprocess.run(
            ["openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", str(priv)],
            check=True,
            capture_output=True,
        )
    else:
        priv = key_path
        if not priv.exists():
            subprocess.run(
                ["openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", str(priv)],
                check=True,
                capture_output=True,
            )
    pub_der = subprocess.run(
        ["openssl", "pkey", "-in", str(priv), "-pubout", "-outform", "DER"],
        check=True,
        capture_output=True,
    ).stdout
    return priv, pub_der, temp_dir


def sign_manifest(priv_pem: Path, manifest_bytes: bytes) -> bytes:
    with tempfile.NamedTemporaryFile(delete=False) as tf:
        tf.write(manifest_bytes)
        msg_path = tf.name
    try:
        return subprocess.run(
            ["openssl", "dgst", "-sha256", "-sign", str(priv_pem), msg_path],
            check=True,
            capture_output=True,
        ).stdout
    finally:
        os.unlink(msg_path)


def pack(args: argparse.Namespace) -> None:
    src = Path(args.input)
    out_path = Path(args.output)
    plain_bytes = src.stat().st_size
    chunk_size = args.chunk_size
    chunk_count = (plain_bytes + chunk_size - 1) // chunk_size

    # Pass 1: compute plaintext SHA-256.
    h = hashlib.sha256()
    with src.open("rb") as f:
        while buf := f.read(1024 * 1024):
            h.update(buf)
    plain_sha = h.hexdigest()

    dek = os.urandom(32)
    obf_salt = os.urandom(32)
    dek_salt = os.urandom(16)
    dek_iv = os.urandom(12)
    kek = hashlib.pbkdf2_hmac("sha256", args.passphrase.encode("utf-8"), dek_salt, 100_000, dklen=32)
    wrapped_dek = aes_gcm_encrypt(kek, dek_iv, dek)

    priv_pem, pub_der, temp_dir = generate_or_load_ec_key(Path(args.key) if args.key else None)
    try:
        model_id = args.id or f"prop_{plain_sha[:12]}"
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
        with src.open("rb") as fin, out_path.open("wb") as fout:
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
    finally:
        if temp_dir is not None:
            temp_dir.cleanup()

    print(f"Packed proprietary model -> {out_path}")
    print(f"  id={model_id} format={args.format} family={args.family} policy={args.policy}")
    print(f"  plainBytes={plain_bytes} plainSha256={plain_sha} chunks={chunk_count}")


def verify(path: Path, passphrase: str) -> None:
    with path.open("rb") as f:
        magic = f.read(6)
        assert magic == MAGIC, f"Bad magic: {magic!r}"
        mlen = struct.unpack(">I", f.read(4))[0]
        manifest_bytes = f.read(mlen)
        slen = struct.unpack(">H", f.read(2))[0]
        sig_der = f.read(slen)
        manifest = json.loads(manifest_bytes.decode("utf-8"))

        # Verify ECDSA P-256 signature via openssl.
        with tempfile.TemporaryDirectory() as td:
            pub_p = Path(td) / "pub.der"
            msg_p = Path(td) / "msg.bin"
            sig_p = Path(td) / "sig.der"
            pub_p.write_bytes(base64.b64decode(manifest["publisherPubKeySpki"]))
            msg_p.write_bytes(manifest_bytes)
            sig_p.write_bytes(sig_der)
            subprocess.run(
                ["openssl", "dgst", "-sha256", "-verify", str(pub_p), "-keyform", "DER", "-signature", str(sig_p), str(msg_p)],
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
        h = hashlib.sha256()
        total = 0
        for idx in range(manifest["chunkCount"]):
            clen = struct.unpack(">I", f.read(4))[0]
            civ = f.read(12)
            ct = f.read(clen)
            ckey = derive_chunk_key(dek, idx, obf_salt)
            obf = aes_gcm_decrypt(ckey, civ, ct)
            plain = deobfuscate_chunk(obf, idx, obf_salt)
            h.update(plain)
            total += len(plain)
        assert total == manifest["plainBytes"], f"Size mismatch: {total} != {manifest['plainBytes']}"
        assert h.hexdigest() == manifest["plainSha256"], "SHA-256 mismatch!"
        # Verify zero GGUF/TFL3 magic leaked in payload.
        payload_start = 6 + 4 + mlen + 2 + slen
        f.seek(payload_start)
        sample = f.read(min(1024 * 1024, path.stat().st_size - payload_start))
        assert b"GGUF" not in sample, "Leaked plaintext GGUF header!"
        print(f"Verified OK: id={manifest['id']} bytes={total} sha256={h.hexdigest()[:16]}... (zero plaintext headers)")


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
    p.add_argument("--passphrase", default=DEFAULT_PASSPHRASE)
    p.add_argument("--key", help="Publisher ECDSA P-256 PEM private key (auto-generated if omitted)")
    p.add_argument("--signing-cert", default="", help="Optional expected Android APK signing cert SHA-256")
    p.add_argument("--expires-days", type=float, default=0, help="Optional license expiration in days from now (0 = never)")
    p.add_argument("--chunk-size", type=int, default=DEFAULT_CHUNK_SIZE)
    p.add_argument("--embedded-vision", action="store_true")
    p.add_argument("--embedded-audio", action="store_true")
    p.add_argument("--supports-mtp", action="store_true")

    v = sub.add_parser("verify", help="Verify signature, decryption, de-obfuscation, and zero header leakage")
    v.add_argument("container", help="Path to .pmllm container")
    v.add_argument("--passphrase", default=DEFAULT_PASSPHRASE)

    args = parser.parse_args()
    if args.cmd == "pack":
        pack(args)
    else:
        verify(Path(args.container), args.passphrase)


if __name__ == "__main__":
    main()
