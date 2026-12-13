"""Content-addressed SHA-256 Model & Dataset Registry, GGUF header parser, and device sync."""

from __future__ import annotations

import asyncio
import hashlib
import json
import logging
import struct
from pathlib import Path

from .db import ProfilerStore
from .models import DatasetItem, DatasetRecord, ModelArtifact
from .transport.base import DeviceTransport
from .transport.mock import MockTransport

logger = logging.getLogger(__name__)

# Mirrors Pocket Chat's catalog (`lib/data/catalog.dart`) so profiles work seamlessly.
BUILTIN_MODELS: list[ModelArtifact] = [
    ModelArtifact(
        id="e2bQ2",
        label="Gemma 4 E2B · Q2_K_P",
        family="gemma4",
        format="gguf",
        engine="llama_cpp",
        quant="Q2_K_P",
        params_b=2.3,
        bytes=3_009_448_896,
        sha256="c9213a33b16d513482790bb7092243f783a450e35f7deca584a41e0470afdb97",
        projector_name="mmproj-Gemma-4-E2B-Uncensored-HauhauCS-Aggressive-f16.gguf",
        projector_bytes=985_570_240,
        supports_gpu=True,
        supports_lora=True,
    ),
    ModelArtifact(
        id="e2bQ4",
        label="Gemma 4 E2B · Q4_K_P",
        family="gemma4",
        format="gguf",
        engine="llama_cpp",
        quant="Q4_K_P",
        params_b=2.3,
        bytes=3_450_277_824,
        sha256="aa866c1e514468f3d0f33971679d63c11b7c9c47acddd1cc5785fc467e52c21d",
        projector_name="mmproj-Gemma-4-E2B-Uncensored-HauhauCS-Aggressive-f16.gguf",
        projector_bytes=985_570_240,
        supports_gpu=True,
        supports_lora=True,
    ),
    ModelArtifact(
        id="e2bQ8",
        label="Gemma 4 E2B · Q8_K_P",
        family="gemma4",
        format="gguf",
        engine="llama_cpp",
        quant="Q8_K_P",
        params_b=2.3,
        bytes=5_036_057_536,
        sha256="dfee358c38cc41419dd538d9afe2e22245738c752a2e6b5adb9a6654cf30d67b",
        projector_name="mmproj-Gemma-4-E2B-Uncensored-HauhauCS-Aggressive-f16.gguf",
        projector_bytes=985_570_240,
        supports_gpu=True,
        supports_lora=True,
    ),
    ModelArtifact(
        id="e2bLite",
        label="Gemma 4 E2B-IT · LiteRT",
        family="gemma4",
        format="litertlm",
        engine="litert_lm",
        quant="INT4",
        params_b=2.3,
        bytes=2_588_147_712,
        sha256="181938105e0eefd105961417e8da75903eacda102c4fce9ce90f50b97139a63c",
        supports_mtp=True,
        supports_npu=True,
        supports_gpu=True,
        supports_lora=True,
        embedded_vision=True,
        embedded_audio=True,
    ),
    ModelArtifact(
        id="e4bQ2",
        label="Gemma 4 E4B · Q2_K_P",
        family="gemma4",
        format="gguf",
        engine="llama_cpp",
        quant="Q2_K_P",
        params_b=4.5,
        bytes=4_431_882_208,
        sha256="1292d4767733de9e182a9bfd274d371103f0695cc0ca1f5f6678e5a855942d42",
        projector_name="mmproj-Gemma-4-E4B-Uncensored-HauhauCS-Aggressive-f16.gguf",
        projector_bytes=990_288_832,
        supports_gpu=True,
        supports_lora=True,
    ),
    ModelArtifact(
        id="e4bQ4",
        label="Gemma 4 E4B · Q4_K_P",
        family="gemma4",
        format="gguf",
        engine="llama_cpp",
        quant="Q4_K_P",
        params_b=4.5,
        bytes=5_369_246_688,
        sha256="05146429870f4ec4c16882f44bec29c51e4797463ad7080044a5c748cabb2486",
        projector_name="mmproj-Gemma-4-E4B-Uncensored-HauhauCS-Aggressive-f16.gguf",
        projector_bytes=990_288_832,
        supports_gpu=True,
        supports_lora=True,
    ),
    ModelArtifact(
        id="e4bQ8",
        label="Gemma 4 E4B · Q8_K_P",
        family="gemma4",
        format="gguf",
        engine="llama_cpp",
        quant="Q8_K_P",
        params_b=4.5,
        bytes=8_133_226_464,
        sha256="a4c4177f9fd7e3f56522675afb742f079a53f9226195b7db5e9888c872f053da",
        projector_name="mmproj-Gemma-4-E4B-Uncensored-HauhauCS-Aggressive-f16.gguf",
        projector_bytes=990_288_832,
        supports_gpu=True,
        supports_lora=True,
    ),
    ModelArtifact(
        id="e4bLite",
        label="Gemma 4 E4B-IT · LiteRT",
        family="gemma4",
        format="litertlm",
        engine="litert_lm",
        quant="INT4",
        params_b=4.5,
        bytes=3_659_530_240,
        sha256="0b2a8980ce155fd97673d8e820b4d29d9c7d99b8fa6806f425d969b145bd52e0",
        supports_mtp=True,
        supports_npu=True,
        supports_gpu=True,
        supports_lora=True,
        embedded_vision=True,
        embedded_audio=True,
    ),
    ModelArtifact(
        id="qwen35_2b_q4",
        label="Qwen3.5 2B · Q4_K_M",
        family="qwen35",
        format="gguf",
        engine="llama_cpp",
        quant="Q4_K_M",
        params_b=2.0,
        bytes=1_270_808_032,
        sha256="be3ccca13a9d1bc8b67165ea80bd103cd6151a37ad131183cc7ca388f78d9517",
        projector_name="mmproj-Qwen3.5-2B-Uncensored-HauhauCS-Aggressive-f16.gguf",
        projector_bytes=668_226_688,
        supports_gpu=True,
        supports_lora=True,
    ),
    ModelArtifact(
        id="qwen3_06b_q8",
        label="Qwen3 0.6B · Q8_0",
        family="qwen3",
        format="gguf",
        engine="llama_cpp",
        quant="Q8_0",
        params_b=0.6,
        bytes=639_447_584,
        sha256="a7d6bd3e00bbc2ab41f99bd436dc53b02e613b34855b4750d56370cbb1e8e558",
        supports_gpu=True,
        supports_lora=True,
    ),
    ModelArtifact(
        id="qwen3_06b_executorch",
        label="Qwen3 0.6B · XNNPACK",
        family="qwen3",
        format="pte",
        engine="executorch",
        quant="INT4",
        params_b=0.6,
        bytes=492_501_248,
        sha256="8d4f3113ec800accd35b72743c64a8de8343650f449dcd94a96c21ef838014b7",
        tokenizer_name="qwen3_0.6b_tokenizer.json",
        supports_gpu=False,
        supports_lora=False,
    ),
    ModelArtifact(
        id="qwen25_05b_onnx",
        label="Qwen2.5 0.5B · ONNX INT4",
        family="qwen3",
        format="onnx",
        engine="onnx",
        quant="INT4",
        params_b=0.5,
        bytes=877_989_556,
        supports_gpu=False,
        supports_lora=False,
    ),
    ModelArtifact(
        id="phi4_mini_onnx",
        label="Phi-4 Mini · ONNX INT4",
        family="phi",
        format="onnx",
        engine="onnx",
        quant="INT4",
        params_b=3.8,
        bytes=4_930_563_630,
        supports_gpu=False,
        supports_lora=False,
    ),
]


def resolve_bundled_dir(name: str) -> Path | None:
    """Locate bundled profiler directories (`datasets`, `examples`) across dev & installed layouts."""
    here = Path(__file__).resolve()
    candidates = [
        *(parent / name for parent in here.parents[:5]),
        Path.cwd() / name,
        Path.cwd() / "profiler" / name,
    ]
    for candidate in candidates:
        if candidate.is_dir():
            return candidate
    return None


def compute_file_sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def inspect_gguf_header(path: Path) -> dict[str, str | int]:
    """Read GGUF v2/v3 header magic & basic metadata safely without loading weights."""
    info: dict[str, str | int] = {"bytes": path.stat().st_size}
    with path.open("rb") as fh:
        magic = fh.read(4)
        if magic != b"GGUF":
            return info
        hdr = fh.read(20)
        if len(hdr) < 20:
            logger.warning("Truncated GGUF header in %s (%d bytes)", path, len(hdr))
            return info
        version, tensor_count, kv_count = struct.unpack("<IQQ", hdr)
        info["gguf_version"] = version
        info["tensor_count"] = tensor_count
        info["kv_count"] = kv_count
    return info


def load_jsonl_dataset(path: Path, dataset_id: str | None = None, name: str | None = None) -> DatasetRecord:
    raw = path.read_bytes()
    sha = hashlib.sha256(raw).hexdigest()
    items: list[DatasetItem] = []
    categories: set[str] = set()
    for idx, line in enumerate(raw.decode("utf-8").splitlines(), start=1):
        line = line.strip()
        if not line:
            continue
        obj = json.loads(line)
        if "id" not in obj:
            obj["id"] = f"item_{idx}"
        item = DatasetItem.model_validate(obj)
        items.append(item)
        categories.add(item.category)
    ds_id = dataset_id or path.stem
    return DatasetRecord(
        id=ds_id,
        name=name or path.stem.replace("_", " ").title(),
        path=str(path.resolve()),
        sha256=sha,
        item_count=len(items),
        categories=sorted(categories),
        items=items,
    )


def seed_defaults(store: ProfilerStore, datasets_dir: Path | None = None) -> None:
    """Populate built-in Pocket Chat catalog models and starter JSONL datasets if missing."""
    existing_models = {m.id for m in store.list_models()}
    for m in BUILTIN_MODELS:
        if m.id not in existing_models:
            store.upsert_model(m)

    if datasets_dir is None:
        datasets_dir = resolve_bundled_dir("datasets")
    if datasets_dir and datasets_dir.is_dir():
        existing_ds = {d.id for d in store.list_datasets()}
        for file in sorted(datasets_dir.glob("*.jsonl")):
            if file.stem not in existing_ds:
                try:
                    store.upsert_dataset(load_jsonl_dataset(file))
                except Exception:
                    logger.warning("Failed seeding starter dataset %s", file, exc_info=True)


class ArtifactSyncManager:
    """Pushes local models/assets to phones with SHA-256 skip and capped USB concurrency."""

    def __init__(self, max_concurrent_pushes: int = 2) -> None:
        self._sem = asyncio.Semaphore(max(1, max_concurrent_pushes))

    async def sync_model_if_local(
        self,
        transport: DeviceTransport,
        serial: str,
        model: ModelArtifact,
        remote_dir: str = "/data/local/tmp/mllm_profiler/models",
    ) -> dict[str, str]:
        if isinstance(transport, MockTransport):
            return {"status": "cached", "remote_path": f"{remote_dir}/{model.id}"}
        if not model.local_path:
            return {"status": "assume_installed_on_device", "remote_path": ""}
        local_file = Path(model.local_path)
        if not local_file.is_file():
            logger.warning("Local model file not found for %s: %s", model.id, local_file)
            return {"status": "local_missing_assume_device", "remote_path": ""}

        remote_path = f"{remote_dir}/{local_file.name}"
        expected_sha = model.sha256 or await asyncio.to_thread(compute_file_sha256, local_file)
        remote_sha = await transport.remote_sha256(serial, remote_path)
        if remote_sha and remote_sha == expected_sha.lower():
            return {"status": "cached", "remote_path": remote_path}

        async with self._sem:
            logger.info("Pushing %s to %s:%s", local_file.name, serial, remote_path)
            await transport.push_file(serial, local_file, remote_path)
        return {"status": "pushed", "remote_path": remote_path}
