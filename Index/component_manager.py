"""Manage optional local models and the pinned Apple Silicon inference libraries."""

import base64
import fcntl
import hashlib
import io
import json
import math
import os
import platform
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import zipfile
from contextlib import contextmanager
from pathlib import Path, PurePosixPath

import embedding_search
from component_download import clear_downloads, download_verified
from index_storage import private_directory

REGISTRY = Path(__file__).with_name("component-catalog.json")
MODEL_FILES = ("image.onnx", "text.onnx", "tokenizer.model")
NATIVE = "vision"
RUNTIME_ID = "arm64-cp314-v1"
MODEL_ID = "siglip2-base"
CHUNK = 1024 * 1024


def copy_and_verify(entry, source, dest, label, progress):
    limit = entry["bytes"]
    digest = hashlib.sha256()
    received, reported = 0, -1
    with source, dest.open("xb") as handle:
        while data := source.read(CHUNK):
            received += len(data)
            if received > limit:
                raise ValueError(f"{entry['file']} 的大小与发布记录不一致")
            digest.update(data)
            handle.write(data)
            percent = received * 100 // limit
            if percent // 5 != reported:
                progress(f"{label} · {percent}%")
                reported = percent // 5
    if received != limit or digest.hexdigest() != entry["sha256"]:
        raise ValueError(f"{entry['file']} 未通过 SHA-256 校验。请重新获取组件。")


@contextmanager
def component_source(location):
    if location and location.is_file():
        with zipfile.ZipFile(location) as archive:
            yield archive.open
    elif location and location.is_dir():
        yield lambda name: regular_child(location, name).open("rb")
    elif location:
        raise ValueError("请选择现有的组件 ZIP 或文件夹")
    else:
        yield None


def regular_child(folder, name):
    path = folder / name
    if not stat.S_ISREG(path.lstat().st_mode):
        raise ValueError(f"需要普通文件：{name}")
    return path


def unpack_wheel(wheel, dest):
    # Only importable package files and distribution metadata are needed.
    with zipfile.ZipFile(wheel) as archive:
        for info in archive.infolist():
            path = PurePosixPath(info.filename)
            if path.is_absolute() or ".." in path.parts or "\\" in info.filename:
                raise ValueError("推理库包含无效文件路径")
            if stat.S_ISLNK(info.external_attr >> 16):
                raise ValueError("推理库包含不受支持的符号链接")
            if info.is_dir() or path.parts[0].endswith(".data"):
                continue
            file = dest.joinpath(*path.parts)
            file.parent.mkdir(parents=True, exist_ok=True)
            with archive.open(info) as src, file.open("xb") as dst:
                shutil.copyfileobj(src, dst)


def probe_runtime(path):
    sys.path.insert(0, str(path))
    import numpy
    import onnxruntime
    import sentencepiece
    from PIL import Image
    from google.protobuf import __version__ as protobuf_version
    from flatbuffers import __version__ as flatbuffers_version
    from packaging import __version__ as packaging_version
    onnxruntime.disable_telemetry_events()
    if "CPUExecutionProvider" not in onnxruntime.get_available_providers():
        raise ValueError("未找到 ONNX CPU 推理组件")
    return [onnxruntime.__version__, numpy.__version__, Image.__version__, sentencepiece.__version__,
            protobuf_version, flatbuffers_version, packaging_version]


class Components:
    def __init__(self, directory):
        self.root = directory
        self.models = directory / "Models"
        self.runtime = directory / RUNTIME_ID
        self.selection = directory / "active.json"
        self.downloads = directory / ".downloads"
        self.registry = json.loads(REGISTRY.read_text(encoding="utf-8"))

    def ready_runtime(self):
        required = ("onnxruntime", "numpy", "PIL", "sentencepiece", "google/protobuf",
                    "flatbuffers", "packaging", "verified.json")
        return all((self.runtime / name).exists() for name in required)

    def verify_runtime(self, path):
        script = """import sys, json
sys.path.insert(0, sys.argv[1])
from component_manager import probe_runtime
from pathlib import Path
print(json.dumps(probe_runtime(Path(sys.argv[2]))))
"""
        proc = subprocess.run([sys.executable, "-E", "-s", "-B", "-S", "-c", script,
                               str(REGISTRY.parent), str(path)], capture_output=True, text=True, timeout=20)
        if proc.returncode:
            detail = proc.stderr.strip().splitlines()
            raise ValueError(detail[-1][:300] if detail else "推理库退出异常")
        if json.loads(proc.stdout) != [row["version"] for row in self.registry["libraries"]]:
            raise ValueError("推理库版本不匹配")

    def selected(self):
        if not self.selection.exists():
            return NATIVE
        value = json.loads(self.selection.read_text(encoding="utf-8")).get("id")
        if value == NATIVE or isinstance(value, str) and self.valid_model_id(value):
            return value
        raise ValueError("活动模型设置无效")

    def visual_enabled(self):
        # Existing installations with an explicit model selection retain it.
        # A fresh installation starts in the lightweight manual-tag mode.
        if not self.selection.exists():
            return False
        value = json.loads(self.selection.read_text(encoding="utf-8"))
        enabled = value.get("enabled", True)
        if not isinstance(enabled, bool):
            raise ValueError("画面检索设置无效")
        return enabled

    @staticmethod
    def valid_model_id(value):
        return value == MODEL_ID or re.fullmatch(r"custom-[0-9a-f]{64}", value) is not None

    def installed(self, identifier):
        path = self.models / identifier
        if not all((path / file).is_file() for file in (*MODEL_FILES, "profile.json")):
            return False
        return identifier != MODEL_ID or all((path / item["file"]).stat().st_size == item["bytes"]
                                             for item in self.registry["model"]["files"])

    def verified_recommended(self):
        if not self.installed(MODEL_ID):
            return False
        for item in self.registry["model"]["files"]:
            path = self.models / MODEL_ID / item["file"]
            with path.open("rb") as source:
                if hashlib.file_digest(source, "sha256").hexdigest() != item["sha256"]:
                    return False
        return True

    def engine(self, value):
        if value == NATIVE:
            return None
        return self.registry["model"]["profile"]["engine"] if value == MODEL_ID else value

    def status(self, verify=False):
        from action_components import ActionComponents
        recommended = self.registry["model"]
        models = [
            dict(id=NATIVE, name="macOS Vision", detail="系统场景标签 · 适合常见物体和场景关键词",
                 installed=True, requires_runtime=False),
            dict(id=MODEL_ID, name="SigLIP 2 Base", detail="中文图文检索 · 与 v0.3.6 的画面索引兼容",
                 installed=self.verified_recommended() if verify else self.installed(MODEL_ID), requires_runtime=True,
                 source=recommended["source"], bytes=sum(i["bytes"] for i in recommended["files"])),
        ]
        if self.models.is_dir():
            for folder in sorted(self.models.iterdir()):
                if not folder.name.startswith("custom-") or not self.valid_model_id(folder.name):
                    continue
                if not self.installed(folder.name):
                    continue
                config = embedding_search.profile(folder)
                models.append(dict(id=folder.name, name=config["name"], detail="本地导入 · SigLIP 2 224",
                                   installed=True, requires_runtime=True,
                                   bytes=sum((folder / file).stat().st_size for file in MODEL_FILES)))
        libs = self.registry["libraries"]
        ready = self.ready_runtime()
        runtime_error = None
        if ready and verify:
            try:
                self.verify_runtime(self.runtime)
            except (ValueError, OSError, subprocess.SubprocessError) as error:
                ready, runtime_error = False, str(error)
        return dict(models=models, selected=self.selected(), visual_enabled=self.visual_enabled(), libraries=libs, runtime_installed=ready,
                    runtime_error=runtime_error, runtime_bytes=sum(i["bytes"] for i in libs), directory=str(self.root),
                    python_version=platform.python_version(), python_architecture=platform.machine(),
                    action=ActionComponents(self).status())

    @contextmanager
    def mutate(self):
        private_directory(self.root)
        private_directory(self.models)
        flags = os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW
        with os.fdopen(os.open(self.root / ".install.lock", flags, 0o600), "rb+") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise ValueError("已有组件任务正在进行，请稍后重试") from None
            # Only this process can own staging directories while holding the lock.
            for stale in self.root.glob(".install-*"):
                if stale.is_dir() and not stale.is_symlink():
                    shutil.rmtree(stale)
            with tempfile.TemporaryDirectory(prefix=".install-", dir=self.root) as folder:
                yield Path(folder)

    def install_runtime(self, location, stage, progress):
        if self.ready_runtime():
            try:
                self.verify_runtime(self.runtime)
                return
            except (ValueError, OSError, subprocess.SubprocessError):
                progress("正在修复推理库…")
        output = stage / "runtime"
        output.mkdir()
        libs = self.registry["libraries"]
        with component_source(location) as opened:
            for i, item in enumerate(libs, 1):
                label = f"{'导入' if location else '下载'}推理库 {i}/{len(libs)} · {item['name']}"
                progress(label)
                wheel = stage / item["file"]
                if opened:
                    copy_and_verify(item, opened(item["file"]), wheel, label, progress)
                else:
                    download_verified(item, private_directory(self.downloads), wheel, label, progress)
                unpack_wheel(wheel, output)
                wheel.unlink()
        try:
            self.verify_runtime(output)
        except (ValueError, OSError, subprocess.SubprocessError) as error:
            raise ValueError(f"无法载入推理库：{str(error)[:350]}") from None
        (output / "verified.json").write_text(json.dumps([r["version"] for r in libs]), encoding="utf-8")
        self.publish(output, self.runtime, stage)
        clear_downloads(self.downloads, libs)

    def install_model(self, location, stage, progress):
        if self.verified_recommended():
            return
        model = self.registry["model"]
        output = stage / "model"
        output.mkdir()
        with component_source(location) as opened:
            for i, item in enumerate(model["files"], 1):
                label = f"{'导入' if location else '下载'} SigLIP 2 · {i}/{len(model['files'])}"
                progress(label)
                if opened:
                    try:
                        reader = opened(item["file"])
                    except (KeyError, FileNotFoundError):
                        reader = opened(item["upstream_name"])
                    copy_and_verify(item, reader, output / item["file"], label, progress)
                else:
                    download_verified(item, private_directory(self.downloads), output / item["file"], label, progress)
        (output / "profile.json").write_text(json.dumps(model["profile"]), encoding="utf-8")
        self.publish(output, self.models / MODEL_ID, stage)
        clear_downloads(self.downloads, model["files"])

    @staticmethod
    def publish(source, destination, stage):
        previous = stage / "previous"
        try:
            if destination.exists():
                destination.rename(previous)
            source.rename(destination)
        except BaseException:
            if previous.exists() and not destination.exists():
                previous.rename(destination)
            raise

    def import_model(self, folder, stage, progress):
        if not self.ready_runtime():
            raise ValueError("请先安装推理库，再导入并验证模型")
        config_path = folder / "profile.json"
        if config_path.exists():
            config_path = regular_child(folder, "profile.json")
            if config_path.stat().st_size > 8192:
                raise ValueError("profile.json 需小于 8 KiB")
            custom = json.loads(config_path.read_text(encoding="utf-8"))
        else:
            custom = {}
        if not isinstance(custom, dict) or custom.get("kind", "siglip2") != "siglip2":
            raise ValueError("目前仅支持 SigLIP 2 的图文双塔 ONNX 模型")
        name = custom.get("name", folder.name)
        if not isinstance(name, str) or not name.strip() or len(name) > 80:
            raise ValueError("模型名称需在 1 至 80 个字符内")
        threshold = custom.get("minimum_cosine", 0.079)
        if type(threshold) not in (float, int) or not math.isfinite(threshold) or not 0 <= threshold <= 1:
            raise ValueError("minimum_cosine 需在 0 至 1 之间")
        output = stage / "model"
        output.mkdir()
        digest = hashlib.sha256(b"siglip2-224-separate-v1")
        digest.update(str(float(threshold)).encode("ascii"))
        sizes = {"image.onnx": 2 * 2**30, "text.onnx": 2 * 2**30, "tokenizer.model": 32 * 2**20}
        for name_on_disk in MODEL_FILES:
            source = regular_child(folder, name_on_disk)
            file_size = source.stat().st_size
            if not 0 < file_size <= sizes[name_on_disk]:
                raise ValueError(f"模型文件大小超出支持范围：{name_on_disk}")
            progress(f"正在导入 {name_on_disk}…")
            file_digest = hashlib.sha256()
            received = 0
            with source.open("rb") as reader, (output / name_on_disk).open("xb") as writer:
                while data := reader.read(CHUNK):
                    received += len(data)
                    if received > file_size:
                        raise ValueError(f"{name_on_disk} 在导入期间发生变化")
                    writer.write(data)
                    file_digest.update(data)
            if received != file_size:
                raise ValueError(f"{name_on_disk} 在导入期间发生变化")
            digest.update(file_digest.digest())
        identifier = "custom-" + digest.hexdigest()
        if self.installed(identifier):
            return
        config = dict(kind="siglip2", engine=identifier, name=name.strip(), minimum_cosine=threshold,
                      use_scene_evidence=False, self_contained=True)
        (output / "profile.json").write_text(json.dumps(config, ensure_ascii=False), encoding="utf-8")
        progress("正在试运行图像和文本编码器…")
        embedding_search.DIST_PACKAGES = self.runtime
        sys.path.insert(0, str(self.runtime))
        try:
            from PIL import Image
            image = io.BytesIO()
            Image.new("RGB", (224, 224), "#4b83b9").save(image, format="JPEG")
            photo = embedding_search.Model(output, "image")
            pixels = photo.encode_image(base64.b64encode(image.getvalue()))
            del photo
            text = embedding_search.Model(output, "text").encode_text("蓝色画面")
            if len(pixels) != text.size * 4 or not text.size:
                raise ValueError("图像与文本模型输出维度不一致")
        except Exception as error:
            raise ValueError(f"模型试运行失败：{str(error)[:350]}") from None
        self.publish(output, self.models / identifier, stage)

    def use(self, identifier, stage):
        if identifier != NATIVE:
            if not self.valid_model_id(identifier) or not self.installed(identifier):
                raise ValueError("请先安装或导入此模型")
            if not self.ready_runtime():
                raise ValueError("请先安装推理库")
            self.verify_runtime(self.runtime)
        value = stage / "active.json"
        value.write_text(json.dumps({"id": identifier, "enabled": True}), encoding="utf-8")
        os.replace(value, self.selection)

    def set_enabled(self, enabled, stage):
        identifier = self.selected()
        if enabled:
            self.use(identifier, stage)
            return
        value = stage / "active.json"
        value.write_text(json.dumps({"id": identifier, "enabled": False}), encoding="utf-8")
        os.replace(value, self.selection)

    def require_model(self, value):
        if not self.installed(value):
            raise ValueError("当前模型文件缺失。请在「模型与推理库」重新安装或切换模型。")
        if not self.ready_runtime():
            raise ValueError("推理库未就绪。请在「模型与推理库」安装。")
        embedding_search.DIST_PACKAGES = self.runtime
        return self.models / value

    def run(self, args, progress):
        command = args.command
        if command == "components":
            return self.status(verify=True)
        if command == "model-state":
            return {"visual_enabled": self.visual_enabled(), "selected": self.selected()}
        def cancel(_signal, _frame):
            raise SystemExit(130)
        signal.signal(signal.SIGTERM, cancel)
        try:
            with self.mutate() as stage:
                if command == "install-runtime":
                    self.install_runtime(args.location, stage, progress)
                elif command == "install-model":
                    self.install_model(args.location, stage, progress)
                elif command == "import-model":
                    self.import_model(args.folder, stage, progress)
                elif command == "use-model":
                    self.use(args.model, stage)
                elif command == "set-visual-enabled":
                    self.set_enabled(args.enabled == "on", stage)
                elif command in ("install-action-runtime", "install-action-model"):
                    from action_components import ActionComponents
                    ActionComponents(self).install('runtime' if command.endswith('runtime') else 'model',
                                                   args.location, stage, progress)
        except (zipfile.BadZipFile, KeyError) as error:
            raise ValueError(f"组件包不完整或损坏：{error}") from None
        return self.status()
