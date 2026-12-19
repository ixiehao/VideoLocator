"""Optional, locally executed action-search model and its pinned runtime."""

import hashlib
import json
import platform
import shutil
import subprocess
import sys
from pathlib import Path

from component_download import clear_downloads, download_verified
from component_manager import component_source, copy_and_verify, unpack_wheel
from index_storage import private_directory

REGISTRY = Path(__file__).with_name('action-catalog.json')
RUNTIME = 'arm64-cp314-mlx-v1'
MODEL = 'qwen3vl-2b-4bit-action-v1'


class ActionComponents:
    def __init__(self, components):
        self.components = components
        self.runtime = components.root / RUNTIME
        self.model = components.models / MODEL
        self.catalog = json.loads(REGISTRY.read_text(encoding='utf-8'))

    @staticmethod
    def supported():
        version = platform.mac_ver()[0].split('.')
        return platform.machine() == 'arm64' and bool(version[0]) and int(version[0]) >= 26

    def runtime_installed(self):
        return all((self.runtime / p).exists() for p in ('mlx', 'mlx_vlm', 'transformers', 'verified.json'))

    def model_installed(self):
        return all((self.model / item['file']).is_file() and
                   (self.model / item['file']).stat().st_size == item['bytes']
                   for item in self.catalog['model'])

    def status(self):
        return {'supported': self.supported(), 'runtime_installed': self.runtime_installed(),
                'model_installed': self.model_installed(),
                'runtime_bytes': sum(x['bytes'] for x in self.catalog['libraries']),
                'model_bytes': sum(x['bytes'] for x in self.catalog['model'])}

    def verify_runtime(self, path):
        script = ("import sys; sys.path.insert(0,sys.argv[1]); "
                  "import mlx.core as mx; from mlx_vlm import load,generate; "
                  "x=mx.array([1.0]); mx.eval(x); print('ok')")
        result = subprocess.run([sys.executable, '-I', '-B', '-S', '-c', script, str(path)],
                                capture_output=True, text=True, timeout=45,
                                env={'HF_HUB_OFFLINE':'1', 'TRANSFORMERS_OFFLINE':'1',
                                     'PYTHONDONTWRITEBYTECODE':'1'})
        if result.returncode or result.stdout.strip() != 'ok':
            raise ValueError('动作推理库无法启动或当前环境无法访问 Apple GPU')

    def require(self):
        if not self.supported():
            raise ValueError('动作检索需要 Apple Silicon 和 macOS 26 或更新版本')
        if not self.runtime_installed() or not self.model_installed():
            raise ValueError('请先在“模型与推理库”安装动作检索模型和推理库')
        self.verify_runtime(self.runtime)
        for entry in self.catalog['model']:
            path = self.model / entry['file']
            if path.is_symlink():
                raise ValueError('动作模型包含不受支持的符号链接')
            with path.open('rb') as source:
                if hashlib.file_digest(source, 'sha256').hexdigest() != entry['sha256']:
                    raise ValueError('动作模型未通过校验，请重新安装')
        return self.runtime, self.model

    def install(self, which, location, stage, progress):
        if not self.supported():
            raise ValueError('动作检索需要 Apple Silicon 和 macOS 26 或更新版本')
        entries = self.catalog['libraries' if which == 'runtime' else 'model']
        output = stage / 'action-component'
        output.mkdir(mode=0o700)
        cache = private_directory(self.components.downloads)
        with component_source(location) as opened:
            for index, entry in enumerate(entries, 1):
                label = f"动作{'推理库' if which == 'runtime' else '模型'} {index}/{len(entries)}"
                progress(label)
                dest = stage / entry['file'] if which == 'runtime' else output / entry['file']
                if opened:
                    try:
                        reader = opened(entry['file'])
                    except (KeyError, FileNotFoundError):
                        raise ValueError(f"组件包缺少 {entry['file']}") from None
                    copy_and_verify(entry, reader, dest, label, progress)
                else:
                    download_verified(entry, cache, dest, label, progress)
                if which == 'runtime':
                    unpack_wheel(dest, output)
                    dest.unlink()
        if which == 'runtime':
            progress('正在验证动作推理库…')
            self.verify_runtime(output)
            (output / 'verified.json').write_text(json.dumps([x['version'] for x in entries]))
            destination = self.runtime
        else:
            destination = self.model
        self.components.publish(output, destination, stage)
        clear_downloads(cache, entries)
