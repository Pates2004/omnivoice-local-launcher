"""Backend-neutral accelerator detection, validation, and diagnostics.

ROCm deliberately uses PyTorch's ``torch.cuda`` API and the ``cuda:0`` device
string.  The backend name describes the installed runtime; it is not a torch
device type.
"""

from __future__ import annotations

import argparse
import ctypes
import importlib.metadata
import json
import os
import platform
import re
import sys
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any


@dataclass(frozen=True)
class AcceleratorInfo:
    backend: str
    device: str
    name: str
    torch_version: str
    runtime_version: str | None


class AcceleratorUnavailable(RuntimeError):
    """The selected build is installed but its GPU cannot run the workload."""

    def __init__(self, message, *, failed_device=None, alternatives=()):
        super().__init__(message)
        self.failed_device = failed_device
        self.alternatives = alternatives


class DeviceChoiceRequired(AcceleratorUnavailable):
    def __init__(self, devices):
        super().__init__("Choose the device this PyTorch runtime actually exposes.")
        self.devices = devices


def _torch(torch_module=None):
    if torch_module is not None:
        return torch_module
    import torch

    return torch


def _version_attribute(torch_module, name: str) -> str | None:
    value = getattr(getattr(torch_module, "version", None), name, None)
    return str(value) if value is not None else None


def _xpu_name(torch_module, index=0, *, require_identity=False) -> str:
    try:
        return str(torch_module.xpu.get_device_name(index))
    except (AttributeError, RuntimeError) as original:
        try:
            return str(torch_module.xpu.get_device_properties(index).name)
        except (AttributeError, RuntimeError) as fallback:
            if require_identity:
                if isinstance(original, RuntimeError) and isinstance(fallback, AttributeError):
                    raise original from None
                raise
            return "Intel GPU"


def detect_accelerator(torch_module=None, device=None) -> AcceleratorInfo:
    """Return the usable runtime backend without guessing the GPU vendor."""
    torch_module = _torch(torch_module)
    torch_version = str(torch_module.__version__)
    hip_version = _version_attribute(torch_module, "hip")
    cuda_version = _version_attribute(torch_module, "cuda")
    if device == "cpu":
        return AcceleratorInfo("cpu", "cpu", platform.processor() or "CPU", torch_version, None)

    match = re.fullmatch(r"(cuda|xpu):([0-9]+)", device) if device else None
    if device and match is None:
        raise ValueError(f"Invalid accelerator device: {device}")
    index = int(match[2]) if match else 0

    if (match is None or match[1] == "cuda") and torch_module.cuda.is_available():
        if hip_version is not None:
            return AcceleratorInfo(
                backend="rocm",
                device=f"cuda:{index}",
                name=str(torch_module.cuda.get_device_name(index)),
                torch_version=torch_version,
                runtime_version=hip_version,
            )
        if cuda_version is not None:
            return AcceleratorInfo(
                backend="cuda",
                device=f"cuda:{index}",
                name=str(torch_module.cuda.get_device_name(index)),
                torch_version=torch_version,
                runtime_version=cuda_version,
            )

    xpu = getattr(torch_module, "xpu", None)
    if (match is None or match[1] == "xpu") and xpu is not None and xpu.is_available():
        return AcceleratorInfo(
            backend="xpu",
            device=f"xpu:{index}",
            name=_xpu_name(torch_module, index),
            torch_version=torch_version,
            runtime_version=_version_attribute(torch_module, "xpu"),
        )

    if device:
        raise AcceleratorUnavailable(f"The requested device {device} is no longer available.")
    return AcceleratorInfo(
        backend="cpu",
        device="cpu",
        name=platform.processor() or "CPU",
        torch_version=torch_version,
        runtime_version=None,
    )


def preferred_dtype(accelerator: AcceleratorInfo, torch_module=None):
    torch_module = _torch(torch_module)
    if accelerator.backend in {"cuda", "rocm", "xpu"}:
        return torch_module.float16
    return torch_module.float32


def empty_accelerator_cache(accelerator: AcceleratorInfo, torch_module=None) -> None:
    torch_module = _torch(torch_module)
    if accelerator.backend in {"cuda", "rocm"} and torch_module.cuda.is_available():
        torch_module.cuda.empty_cache()
    elif accelerator.backend == "xpu" and torch_module.xpu.is_available():
        torch_module.xpu.empty_cache()


def _match_name(name):
    name = re.sub(r"\(\s*(?:tm|r)\s*\)|[™®]", "", name.casefold())
    return re.sub(r"[^a-z0-9]", "", re.sub(r"^amd\s+", "", name))


def _choose_device(torch_module, backend, name, device):
    kind = "xpu" if backend == "xpu" else "cuda"
    api = getattr(torch_module, kind, None)
    if api is None or not api.is_available():
        raise AcceleratorUnavailable(f"No {backend} device is visible to PyTorch.")
    devices = []
    failures = []
    for index in range(api.device_count()):
        ordinal = f"{kind}:{index}"
        try:
            label = (
                _xpu_name(torch_module, index, require_identity=True)
                if kind == "xpu"
                else str(api.get_device_name(index))
            )
        except (RuntimeError, AssertionError, AttributeError) as exc:
            # A broken adapter need not hide the rest of the device list.
            failures.append(f"{ordinal}: {exc}")
            continue
        devices.append({"device": ordinal, "name": label})
    if not devices:
        if failures:
            raise AcceleratorUnavailable(
                f"Could not identify any {backend} device: {'; '.join(failures)}"
            )
        raise AcceleratorUnavailable(f"No {backend} device is visible to PyTorch.")
    if device:
        # A remembered index can be reused only for the same runtime name.
        matches = [
            item
            for item in devices
            if item["device"] == device
            and (not name or _match_name(item["name"]) == _match_name(name))
        ]
    elif name:
        matches = [item for item in devices if _match_name(item["name"]) == _match_name(name)]
    else:
        matches = devices
    if len(matches) != 1:
        raise DeviceChoiceRequired(devices)
    return matches[0]["device"], devices


def validate_accelerator(
    expected_backend: str,
    torch_module=None,
    *,
    choose_device=False,
    name=None,
    device=None,
    check_attention=False,
) -> AcceleratorInfo:
    """Validate the build identity and execute a real matrix multiplication."""
    torch_module = _torch(torch_module)
    expected_backend = expected_backend.lower()
    if expected_backend not in {"cuda", "rocm", "xpu", "cpu"}:
        raise ValueError(f"Unsupported accelerator backend: {expected_backend}")

    hip_version = _version_attribute(torch_module, "hip")
    cuda_version = _version_attribute(torch_module, "cuda")
    if expected_backend == "cuda" and (cuda_version is None or hip_version is not None):
        raise RuntimeError("The installed PyTorch build is not a valid NVIDIA CUDA build.")
    if expected_backend == "rocm" and (hip_version is None or cuda_version is not None):
        raise RuntimeError("The installed PyTorch build is not a valid AMD ROCm build.")
    if expected_backend == "xpu" and (hip_version is not None or cuda_version is not None):
        raise RuntimeError("The installed PyTorch build is not a valid Intel XPU build.")
    if expected_backend == "cpu" and (
        hip_version is not None
        or cuda_version is not None
        or _version_attribute(torch_module, "xpu") is not None
        or "+xpu" in str(torch_module.__version__)
    ):
        raise RuntimeError("The installed PyTorch build is not CPU-only.")

    devices = []
    try:
        if expected_backend != "cpu" and choose_device:
            device, devices = _choose_device(torch_module, expected_backend, name, device)
        detected = detect_accelerator(torch_module, device)
        if detected.backend != expected_backend:
            raise AcceleratorUnavailable(
                f"Expected {expected_backend}, but PyTorch sees {detected.backend}."
            )
        dtype = preferred_dtype(detected, torch_module)
        x = torch_module.randn((64, 64), device=detected.device, dtype=dtype)
        y = x @ x
        if expected_backend in {"cuda", "rocm"}:
            torch_module.cuda.synchronize(detected.device)
            if not bool(y.is_cuda):
                raise RuntimeError("The accelerator smoke-test result is not on a CUDA/HIP device.")
        elif expected_backend == "xpu":
            torch_module.xpu.synchronize(detected.device)
            if getattr(y.device, "type", None) != "xpu":
                raise RuntimeError("The accelerator smoke-test result is not on an XPU device.")
        elif getattr(y.device, "type", None) != "cpu":
            raise RuntimeError("The CPU smoke-test result is not on the CPU.")
        if not bool(torch_module.isfinite(y).all().item()):
            raise RuntimeError("The accelerator smoke test produced non-finite values.")
        if check_attention and expected_backend != "cpu":
            q = x.reshape(1, 1, 64, 64)
            attention = torch_module.nn.functional.scaled_dot_product_attention(q, q, q)
            if not bool(torch_module.isfinite(attention).all().item()):
                raise RuntimeError("The SDPA smoke test produced non-finite values.")
    except (RuntimeError, AssertionError) as exc:
        if expected_backend == "cpu" or isinstance(exc, DeviceChoiceRequired):
            raise
        if not devices and isinstance(exc, AcceleratorUnavailable):
            raise
        alternatives = [item for item in devices if item["device"] != device]
        raise AcceleratorUnavailable(
            str(exc), failed_device=device, alternatives=alternatives
        ) from exc
    return detected


def _package_version(name: str) -> str:
    try:
        return importlib.metadata.version(name)
    except importlib.metadata.PackageNotFoundError:
        return "not installed"


def _total_ram_gib() -> str:
    try:
        if os.name == "nt":

            class MemoryStatus(ctypes.Structure):
                _fields_ = [
                    ("length", ctypes.c_ulong),
                    ("memory_load", ctypes.c_ulong),
                    ("total_physical", ctypes.c_ulonglong),
                    ("available_physical", ctypes.c_ulonglong),
                    ("total_page_file", ctypes.c_ulonglong),
                    ("available_page_file", ctypes.c_ulonglong),
                    ("total_virtual", ctypes.c_ulonglong),
                    ("available_virtual", ctypes.c_ulonglong),
                    ("available_extended_virtual", ctypes.c_ulonglong),
                ]

            status = MemoryStatus()
            status.length = ctypes.sizeof(status)
            if ctypes.windll.kernel32.GlobalMemoryStatusEx(ctypes.byref(status)):
                return f"{status.total_physical / 1024**3:.1f} GiB"
        page_size = os.sysconf("SC_PAGE_SIZE")
        pages = os.sysconf("SC_PHYS_PAGES")
        return f"{page_size * pages / 1024**3:.1f} GiB"
    except (AttributeError, OSError, ValueError):
        pass
    return "unknown"


def collect_diagnostics(app_version: str = "unknown", torch_module=None) -> dict[str, Any]:
    torch_module = _torch(torch_module)
    info = detect_accelerator(torch_module, os.environ.get("OMNIVOICE_ACTIVE_DEVICE"))
    acceleration_labels = {
        "cuda": "NVIDIA CUDA",
        "rocm": "AMD ROCm",
        "xpu": "Intel XPU",
        "cpu": "CPU only",
    }
    return {
        "omnivoice_version": app_version,
        "python_version": platform.python_version(),
        "acceleration": acceleration_labels[info.backend],
        "backend": info.backend,
        "device": info.device,
        "device_name": info.name,
        "torch_version": info.torch_version,
        "torchaudio_version": _package_version("torchaudio"),
        "cuda_version": _version_attribute(torch_module, "cuda"),
        "hip_version": _version_attribute(torch_module, "hip"),
        "xpu_available": bool(
            getattr(torch_module, "xpu", None) is not None and torch_module.xpu.is_available()
        ),
        "os": platform.platform(),
        "ram": _total_ram_gib(),
    }


def format_diagnostics(app_version: str = "unknown", torch_module=None) -> str:
    data = collect_diagnostics(app_version, torch_module)
    labels = (
        ("OmniVoice version", "omnivoice_version"),
        ("Python", "python_version"),
        ("Acceleration", "acceleration"),
        ("Backend", "backend"),
        ("Device", "device"),
        ("Device name", "device_name"),
        ("torch", "torch_version"),
        ("torchaudio", "torchaudio_version"),
        ("CUDA", "cuda_version"),
        ("HIP", "hip_version"),
        ("XPU available", "xpu_available"),
        ("OS", "os"),
        ("RAM", "ram"),
    )
    return "\n".join(f"{label}: {data[key]}" for label, key in labels)


def check_runtime_requirements(requirements_path: str) -> None:
    """Check declared dependencies without importing the entire application."""
    from packaging.requirements import Requirement

    for line in Path(requirements_path).read_text(encoding="utf-8-sig").splitlines():
        line = line.split("#", 1)[0].strip()
        if not line:
            continue
        requirement = Requirement(line)
        if requirement.marker is not None and not requirement.marker.evaluate():
            continue
        try:
            installed = importlib.metadata.version(requirement.name)
        except importlib.metadata.PackageNotFoundError as exc:
            raise RuntimeError(f"Missing application dependency: {requirement.name}") from exc
        if not requirement.specifier.contains(installed, prereleases=True):
            raise RuntimeError(f"{requirement.name} {installed} does not satisfy {requirement}.")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Inspect the OmniVoice accelerator runtime.")
    parser.add_argument("--validate", choices=("cuda", "rocm", "xpu", "cpu"))
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--requirements", help="Check application dependency versions.")
    parser.add_argument("--choose-device", action="store_true")
    parser.add_argument("--device")
    parser.add_argument("--device-name")
    parser.add_argument("--torch-version")
    parser.add_argument("--torchaudio-version")
    args = parser.parse_args(argv)

    try:
        if args.requirements:
            check_runtime_requirements(args.requirements)
        for package, version in (
            ("torch", args.torch_version),
            ("torchaudio", args.torchaudio_version),
        ):
            installed = _package_version(package)
            if version and installed != version:
                raise RuntimeError(f"Installed {package} {installed} does not match {version}.")
        info = (
            validate_accelerator(
                args.validate,
                choose_device=args.choose_device,
                name=args.device_name,
                device=args.device,
                check_attention=True,
            )
            if args.validate
            else detect_accelerator()
        )
        payload = {
            "ok": True,
            **asdict(info),
            "torchaudio_version": _package_version("torchaudio"),
        }
    except Exception as exc:
        payload = {"ok": False, "error": str(exc), "error_type": type(exc).__name__}
        if isinstance(exc, DeviceChoiceRequired):
            payload["devices"] = exc.devices
        elif isinstance(exc, AcceleratorUnavailable):
            payload["accelerator_unavailable"] = True
            payload["failed_device"] = exc.failed_device
            payload["alternatives"] = exc.alternatives
        if args.json:
            # PowerShell 5.1 decodes native stdout using a legacy code page.
            print(json.dumps(payload, ensure_ascii=True))
        else:
            print(payload["error"], file=sys.stderr)
        return 1

    if args.json:
        print(json.dumps(payload, ensure_ascii=True))
    else:
        print(format_diagnostics())
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
