"""Private macOS storage for the local video catalog."""

import ctypes
import errno
import fcntl
import json
import os
import re
import sqlite3
import stat
import subprocess
import sys
import tempfile
from contextlib import closing, contextmanager
from pathlib import Path

APP_DIRECTORY = "Local Video Search"
INDEX_FILENAME = "视频索引.sqlite3"
CONTROL_DIR = Path.home() / "Library" / "Application Support" / APP_DIRECTORY
LEGACY_DATABASE = Path(__file__).with_name(INDEX_FILENAME)
PREVIEW_NAME = re.compile(r"preview-[0-9a-f]{64}\.(jpg|png|webp|heic)")


def rename_exclusive(source, destination):
    """Publish a file without replacing an existing path."""
    if sys.platform == 'darwin':
        rename = ctypes.CDLL(None, use_errno=True).renamex_np
        rename.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
        rename.restype = ctypes.c_int
        if rename(os.fsencode(source), os.fsencode(destination), 0x00000004) == 0:  # RENAME_EXCL
            return
        error = ctypes.get_errno()
        if error not in (errno.ENOTSUP, errno.EOPNOTSUPP, errno.ENOSYS):
            raise OSError(error, os.strerror(error), str(destination))
        # ExFAT and some macFUSE drivers only implement ordinary rename.
        # Reserve the name exclusively before replacing our empty placeholder.
        fd = os.open(destination, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        try:
            reserved = os.fstat(fd)
            if not owns_reservation(destination, reserved):
                raise FileExistsError(errno.EEXIST, os.strerror(errno.EEXIST), str(destination))
            try:
                os.replace(source, destination)
            except OSError:
                if owns_reservation(destination, reserved):
                    os.unlink(destination)
                raise
        finally:
            os.close(fd)
    else:
        os.link(source, destination, follow_symlinks=False)
        try:
            os.unlink(source)
        except OSError:
            os.unlink(destination)
            raise


def owns_reservation(destination, reserved):
    try:
        current = os.lstat(destination)
    except FileNotFoundError:
        return False
    return (current.st_dev, current.st_ino, current.st_size) == (reserved.st_dev, reserved.st_ino, 0)

# Query the mounted volume and File Provider through Foundation.
VOLUME_INFO = """
ObjC.import('Foundation');
function run(args) {
    const url = $.NSURL.fileURLWithPath($(args[0]));
    return JSON.stringify([
        $.NSURLVolumeIsLocalKey, $.NSURLVolumeSupportsExtendedSecurityKey,
        $.NSURLIsUbiquitousItemKey
    ].map(key => {
        const value = Ref();
        return url.getResourceValueForKeyError(value, key, null)
            ? ObjC.unwrap(value[0]) : null;
    }));
}
"""


def local_directory(path):
    path = path.expanduser().resolve(strict=True)
    if not path.is_dir():
        raise ValueError("请选择已有的本地文件夹")
    for part in path.parts:
        name = part.casefold()
        if name in {"cloudstorage", "mobile documents", "icloud drive", "google drive", "dropbox"} or (
            name.startswith(("onedrive", "google drive -", "dropbox ("))
        ):
            raise ValueError("请选择云同步目录之外的本机位置")
    result = subprocess.run(
        ["/usr/bin/osascript", "-l", "JavaScript", "-e", VOLUME_INFO, str(path)],
        capture_output=True, text=True, check=True,
    )
    is_local, supports_permissions, is_cloud_item = json.loads(result.stdout)
    if not is_local or not supports_permissions or is_cloud_item:
        raise ValueError("索引位置必须是支持文件权限的本机目录")
    for directory in (path, *path.parents):
        mode = directory.stat().st_mode
        if mode & 0o022 and not mode & stat.S_ISVTX:
            raise ValueError(f"上级目录允许其他账号改动：{directory}")
    return path


def check_private(path, *, directory=False):
    info = path.lstat()
    valid_type = stat.S_ISDIR(info.st_mode) if directory else stat.S_ISREG(info.st_mode)
    expected = 0o700 if directory else 0o600
    if not valid_type or (not directory and info.st_nlink != 1):
        raise ValueError(f"索引文件类型不安全，或存在额外的硬链接：{path}")
    if info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != expected:
        raise ValueError(
            "无法将索引限制为仅当前账号读写。此磁盘或挂载方式可能不支持所需的文件权限；"
            "请选择支持账号权限的磁盘或文件夹（例如 APFS）。原视频不会被修改。"
            f"\n位置：{path.parent}"
        )
    listing = subprocess.run(
        ["/bin/ls", "-ldeb", str(path)], capture_output=True, text=True, check=True,
    ).stdout
    if len(listing.splitlines()) != 1:
        raise ValueError(f"索引存储存在额外的访问控制条目：{path}")


def private_directory(path):
    try:
        path.mkdir(mode=0o700)
    except FileExistsError:
        pass
    else:
        subprocess.run(["/bin/chmod", "-N", str(path)], capture_output=True, check=True)
    check_private(path, directory=True)
    return path


def create_private_file(path):
    fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
    os.close(fd)
    check_private(path)


def exists(path):
    return os.path.lexists(path)


def sidecars(path):
    return [path.with_name(path.name + suffix) for suffix in ("-wal", "-shm", "-journal")]


def check_catalog_file(path):
    """Reject links and non-files without requiring private volume permissions."""
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
        raise ValueError(f"索引文件类型不安全，或存在额外的硬链接：{path}")


def publish_database(db, destination):
    """Publish an already committed SQLite image without replaying its writes on the volume."""
    data = db.serialize()
    fd, name = tempfile.mkstemp(prefix='.videolocator-new-', suffix='.sqlite3', dir=destination.parent)
    temporary = Path(name)
    try:
        with os.fdopen(fd, 'wb') as handle:
            handle.write(data)
            handle.flush()
            os.fsync(handle.fileno())
        check_catalog_file(temporary)
        rename_exclusive(temporary, destination)
        directory_fd = os.open(destination.parent, os.O_RDONLY)
        try:
            os.fsync(directory_fd)
        finally:
            os.close(directory_fd)
    finally:
        temporary.unlink(missing_ok=True)


def connect_catalog(path, mode, *, private=True):
    check = check_private if private else check_catalog_file
    check(path)
    for extra in sidecars(path):
        if not exists(extra):
            continue
        try:
            check(extra)
        except FileNotFoundError:
            # A concurrent commit can remove the temporary SQLite journal.
            pass
        except subprocess.CalledProcessError:
            if exists(extra):
                raise
    db = sqlite3.connect(f"{path.as_uri()}?mode={mode}", uri=True)
    db.row_factory = sqlite3.Row
    db.execute("PRAGMA foreign_keys = ON")
    db.execute("PRAGMA temp_store = MEMORY")
    return db


def verify_catalog(db):
    if db.execute("PRAGMA user_version").fetchone()[0] != 1:
        raise ValueError("索引库版本不支持，请检查数据库路径")
    tables = {
        row[0] for row in db.execute("SELECT name FROM sqlite_master WHERE type = 'table'")
    }
    if not {"sources", "assets", "locations"}.issubset(tables):
        raise ValueError("数据库格式与视频索引不符")


def copy_catalog(source, target):
    info = source.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_nlink != 1:
        raise ValueError(f"无法安全迁移索引文件：{source}")
    if any(exists(path) for path in sidecars(source)):
        raise ValueError("旧索引有未关闭的数据库日志，请先关闭使用它的程序")
    if exists(target) or any(exists(path) for path in sidecars(target)):
        raise ValueError(f"目标已存在索引，已保留两处数据：{target}")
    fd, name = tempfile.mkstemp(dir=target.parent, prefix=".index-")
    os.close(fd)
    temp = Path(name)
    try:
        check_private(temp)
        with closing(sqlite3.connect(f"{source.as_uri()}?mode=ro", uri=True)) as old:
            verify_catalog(old)
            with closing(connect_catalog(temp, "rw")) as new:
                old.backup(new)
                verify_catalog(new)
                if new.execute("PRAGMA integrity_check").fetchone()[0] != "ok":
                    raise ValueError("迁移副本未通过完整性检查")
        with temp.open("rb") as data:
            os.fsync(data.fileno())
        os.link(temp, target)
    finally:
        temp.unlink(missing_ok=True)


class Storage:
    def __init__(self, control_dir=CONTROL_DIR):
        control_dir = Path(control_dir)
        self.control = private_directory(local_directory(control_dir.parent) / control_dir.name)
        self.settings = self.control / "storage.json"

    @contextmanager
    def locked(self, shared=False):
        path = self.control / "storage.lock"
        try:
            create_private_file(path)
        except FileExistsError:
            check_private(path)
        fd = os.open(path, os.O_RDWR | os.O_NOFOLLOW)
        try:
            fcntl.flock(fd, fcntl.LOCK_SH if shared else fcntl.LOCK_EX)
            yield
        finally:
            os.close(fd)

    @contextmanager
    def catalog_writer(self):
        path = self.control / 'catalog-write.lock'
        try:
            create_private_file(path)
        except FileExistsError:
            check_private(path)
        fd = os.open(path, os.O_RDWR | os.O_NOFOLLOW)

        @contextmanager
        def hold():
            fcntl.flock(fd, fcntl.LOCK_EX)
            try:
                yield
            finally:
                fcntl.flock(fd, fcntl.LOCK_UN)

        try:
            yield hold
        finally:
            os.close(fd)

    @contextmanager
    def scan_locked(self):
        path = self.control / 'scan.lock'
        try:
            create_private_file(path)
        except FileExistsError:
            check_private(path)
        fd = os.open(path, os.O_RDWR | os.O_NOFOLLOW)
        try:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise ValueError('已有扫描任务正在进行') from None
            yield
        finally:
            os.close(fd)

    def selected_root(self):
        parent = self.control.parent
        if exists(self.settings):
            check_private(self.settings)
            settings = json.loads(self.settings.read_text(encoding="utf-8"))
            if not isinstance(settings, dict) or not isinstance(settings.get("parent"), str):
                raise ValueError("索引位置设置已损坏")
            parent = Path(settings["parent"])
            if not parent.is_absolute():
                raise ValueError("索引位置需要绝对路径")
        selected = local_directory(parent) / APP_DIRECTORY
        check_private(selected, directory=True)
        return selected

    def database(self):
        return self.selected_root() / INDEX_FILENAME

    def legacy_database(self):
        """Locate an old total index even when its selected disk is offline."""
        parent = self.control.parent
        if exists(self.settings):
            check_private(self.settings)
            settings = json.loads(self.settings.read_text(encoding='utf-8'))
            if not isinstance(settings, dict) or not isinstance(settings.get('parent'), str):
                raise ValueError('旧索引位置设置已损坏')
            parent = Path(settings['parent'])
            if not parent.is_absolute():
                raise ValueError('旧索引位置需要绝对路径')
        return parent / APP_DIRECTORY / INDEX_FILENAME

    def preview_dir(self):
        return private_directory(self.control / "PreviewCache")

    def clear_previews(self):
        cleared = 0
        for item in self.preview_dir().iterdir():
            if PREVIEW_NAME.fullmatch(item.name):
                check_private(item)
                item.unlink()
                cleared += 1
        return cleared

    def set_root(self, folder):
        current = self.database()
        parent = local_directory(folder) if folder else self.control.parent
        target = private_directory(parent / APP_DIRECTORY) / INDEX_FILENAME
        if current == target:
            return {"database": str(current)}
        with closing(connect_catalog(current, "ro")) as db:
            verify_catalog(db)
        copy_catalog(current, target)
        try:
            fd, name = tempfile.mkstemp(dir=self.control, prefix=".settings-")
            temp = Path(name)
            try:
                with os.fdopen(fd, "w", encoding="utf-8") as file:
                    json.dump({"parent": str(parent)}, file)
                    file.flush()
                    os.fsync(file.fileno())
                check_private(temp)
                temp.replace(self.settings)
            finally:
                temp.unlink(missing_ok=True)
        except (OSError, ValueError, subprocess.SubprocessError):
            target.unlink(missing_ok=True)
            raise
        return migration_result(current, target)


def migration_result(source, target):
    result = {"database": str(target)}
    try:
        source.unlink()
    except OSError as error:
        result["cleanupError"] = str(error)
        result["oldDatabase"] = str(source)
    return result
