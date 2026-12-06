"""Dual on-device execution harnesses (Mode A: Pocket Chat app, Mode B: Native CLI)."""

from .app_harness import AppHarnessAdapter
from .base import HarnessAdapter, HarnessTurnOutput
from .native_cli_harness import NativeCliHarnessAdapter

__all__ = [
    "HarnessAdapter",
    "HarnessTurnOutput",
    "AppHarnessAdapter",
    "NativeCliHarnessAdapter",
]
