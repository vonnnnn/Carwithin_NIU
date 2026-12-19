#!/usr/bin/env python3
"""本地离线打包 CarWithin IPA。

把操作者本地持有的 MFi 身份三件套注入已脱敏、未签名的发布 IPA：

    certificate.p7b  leaf.cer  private.x963

默认处理 Release/CarWithin-1.5.31-niu-unsigned-sanitized.ipa（并校验内置
SHA-256）；也可用 --ipa 指定其它未签名 IPA（例如 CI 产出的
CarWithin-NIU-<sha>-unsigned.ipa）。脚本只读取上述三个文件，不联网、
不签名、不修改原始 IPA。输出到 build/<输入文件名>-local-unsigned.ipa，
并使用原子链接发布，拒绝覆盖已有输出。build/ 已被 .gitignore 忽略。
"""

from __future__ import annotations

import argparse
import hashlib
import os
import shutil
import stat
import sys
import tempfile
import time
import zipfile
from pathlib import Path

from cryptography import x509
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.serialization import Encoding, pkcs7

PROJECT_ROOT = Path(__file__).resolve().parent.parent
RELEASE_IPA = PROJECT_ROOT / "Release" / "CarWithin-1.5.31-niu-unsigned-sanitized.ipa"
RELEASE_SHA256 = "cd8bc5d8ccae077a3e8dceeb6d4192ea4ba02de0ee7f556be07e2969068346f7"
DEFAULT_OUTPUT_NAME = "CarWithin-1.5.31-niu-local-unsigned.ipa"
BUILD_DIR = PROJECT_ROOT / "build"
APP_ROOT = "Payload/TDSCarKit.app"
MAX_IDENTITY_BYTES = 65_536
P256_ORDER = 0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551


class PackageError(Exception):
    """面向操作者的可读错误，不携带原始加密库异常文本。"""


class _Parser(argparse.ArgumentParser):
    def format_usage(self) -> str:
        return super().format_usage().replace("usage: ", "用法：", 1)

    def format_help(self) -> str:
        text = super().format_help()
        return (
            text.replace("usage: ", "用法：", 1)
            .replace("positional arguments:", "位置参数：")
            .replace("options:", "选项：")
        )

    def error(self, message: str) -> None:
        self.print_usage(sys.stderr)
        self.exit(2, "错误：参数无效，请使用 --help 查看中文说明。\n")


def _configure_output() -> None:
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding="utf-8", errors="replace")
        except (AttributeError, OSError, ValueError):
            pass


def _read_identity_file(folder: Path, name: str) -> bytes:
    path = folder / name
    try:
        info = path.lstat()
    except OSError:
        raise PackageError(f"身份文件缺失或不可读：{name}") from None
    if not stat.S_ISREG(info.st_mode):
        raise PackageError(f"身份文件必须是普通文件：{name}")
    if info.st_size <= 0 or info.st_size > MAX_IDENTITY_BYTES:
        raise PackageError(f"身份文件大小无效：{name}（必须为 1 到 65536 字节）")
    try:
        data = path.read_bytes()
    except OSError:
        raise PackageError(f"无法读取身份文件：{name}") from None
    if not data or len(data) > MAX_IDENTITY_BYTES:
        raise PackageError(f"身份文件大小无效：{name}（必须为 1 到 65536 字节）")
    return data


def _validate_identity(folder: Path) -> tuple[tuple[str, bytes], ...]:
    """校验三件套并返回 (zip 内文件名, 内容) 列表。"""
    chain = _read_identity_file(folder, "certificate.p7b")
    leaf = _read_identity_file(folder, "leaf.cer")
    key = _read_identity_file(folder, "private.x963")

    try:
        certificate = x509.load_der_x509_certificate(leaf)
    except Exception:
        raise PackageError("leaf.cer 不是有效的 DER 证书") from None

    try:
        public_key = certificate.public_key()
    except Exception:
        raise PackageError("leaf.cer 的公钥无效") from None
    if not isinstance(public_key, ec.EllipticCurvePublicKey):
        raise PackageError("leaf.cer 必须包含 EC 公钥")
    if public_key.curve.name != "secp256r1" or public_key.key_size != 256:
        raise PackageError("leaf.cer 必须使用 P-256（secp256r1）公钥")

    try:
        chain_certificates = pkcs7.load_der_pkcs7_certificates(chain)
    except Exception:
        raise PackageError("certificate.p7b 不是有效的 DER PKCS#7 证书链") from None
    if not chain_certificates:
        raise PackageError("certificate.p7b 中没有证书")
    if not any(
        candidate.public_bytes(Encoding.DER) == leaf for candidate in chain_certificates
    ):
        raise PackageError("certificate.p7b 中不包含与 leaf.cer 相同的证书")

    if len(key) != 97 or key[0] != 0x04:
        raise PackageError("private.x963 不是 97 字节的 X9.63 私钥")
    point_x = int.from_bytes(key[1:33], "big")
    point_y = int.from_bytes(key[33:65], "big")
    scalar = int.from_bytes(key[65:97], "big")
    expected = public_key.public_numbers()
    if (point_x, point_y) != (expected.x, expected.y):
        raise PackageError("private.x963 与 leaf.cer 的公钥不匹配")
    if not 0 < scalar < P256_ORDER:
        raise PackageError("private.x963 的私钥值无效")
    try:
        derived = ec.derive_private_key(scalar, ec.SECP256R1())
    except Exception:
        raise PackageError("private.x963 的私钥值无效") from None
    derived_numbers = derived.public_key().public_numbers()
    if (derived_numbers.x, derived_numbers.y) != (point_x, point_y):
        raise PackageError("private.x963 与 leaf.cer 的公钥不匹配")

    return (
        ("certificate.p7b", chain),
        ("leaf.cer", leaf),
        ("private.x963", key),
    )


def _sha256(path: Path) -> str:
    digest = hashlib.sha256()
    try:
        with path.open("rb") as stream:
            for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(chunk)
    except OSError:
        raise PackageError("无法读取输入 IPA") from None
    return digest.hexdigest()


def _zip_timestamp() -> tuple[int, int, int, int, int, int]:
    now = time.localtime()
    return (
        max(now.tm_year, 1980),
        now.tm_mon,
        now.tm_mday,
        now.tm_hour,
        now.tm_min,
        now.tm_sec - now.tm_sec % 2,
    )


def _inspect_release(ipa: Path, entries: tuple[tuple[str, bytes], ...]) -> list[zipfile.ZipInfo]:
    try:
        with zipfile.ZipFile(ipa, "r") as archive:
            infos = archive.infolist()
            names = archive.namelist()
    except (zipfile.BadZipFile, OSError, zipfile.LargeZipFile):
        raise PackageError("输入 IPA 不是有效的 zip 文件") from None

    if len(names) != len(set(names)):
        raise PackageError("输入 IPA 包含重复条目，拒绝处理")
    if f"{APP_ROOT}/" not in names:
        raise PackageError(f"输入 IPA 中缺少 {APP_ROOT}/")
    if any(f"{APP_ROOT}/{name}" in names for name, _ in entries):
        raise PackageError("输入 IPA 中已存在身份文件，拒绝覆盖")
    return infos


def _append_entries(path: Path, entries: tuple[tuple[str, bytes], ...]) -> None:
    try:
        with zipfile.ZipFile(
            path, mode="a", compression=zipfile.ZIP_DEFLATED, allowZip64=True
        ) as archive:
            existing = set(archive.namelist())
            for name, data in entries:
                member = f"{APP_ROOT}/{name}"
                if member in existing:
                    raise PackageError("发布 IPA 中已存在身份文件，拒绝覆盖")
                info = zipfile.ZipInfo(member, date_time=_zip_timestamp())
                info.compress_type = zipfile.ZIP_DEFLATED
                info.create_system = 3
                info.external_attr = (stat.S_IFREG | 0o644) << 16
                archive.writestr(info, data)
    except PackageError:
        raise
    except (zipfile.BadZipFile, zipfile.LargeZipFile, OSError):
        raise PackageError("无法写入本地 IPA 副本") from None


def _verify_package(
    path: Path,
    original_infos: list[zipfile.ZipInfo],
    entries: tuple[tuple[str, bytes], ...],
) -> None:
    added = {f"{APP_ROOT}/{name}": data for name, data in entries}
    original_names = {info.filename for info in original_infos}
    try:
        with zipfile.ZipFile(path, "r") as archive:
            if archive.testzip() is not None:
                raise PackageError("本地 IPA 副本 CRC 校验失败")
            names = archive.namelist()
            if len(names) != len(set(names)):
                raise PackageError("本地 IPA 副本包含重复条目")
            if set(names) != original_names | set(added):
                raise PackageError("本地 IPA 副本条目与预期不一致")
            for original in original_infos:
                current = archive.getinfo(original.filename)
                if (
                    current.CRC != original.CRC
                    or current.file_size != original.file_size
                    or current.compress_type != original.compress_type
                ):
                    raise PackageError("本地 IPA 副本未完整保留原始条目")
            for member, data in added.items():
                if archive.read(member) != data:
                    raise PackageError("本地 IPA 副本中的身份文件校验失败")
    except PackageError:
        raise
    except (zipfile.BadZipFile, zipfile.LargeZipFile, OSError, KeyError):
        raise PackageError("本地 IPA 副本校验失败") from None


def _publish(temporary: Path, target: Path) -> None:
    try:
        relative = target.relative_to(PROJECT_ROOT)
    except ValueError:
        relative = target
    if target.exists():
        raise PackageError(f"输出文件已存在，拒绝覆盖：{relative}")
    try:
        os.link(temporary, target)
    except FileExistsError:
        raise PackageError(f"输出文件已存在，拒绝覆盖：{relative}") from None
    except OSError:
        raise PackageError("无法原子发布输出文件") from None


def _output_for(ipa: Path, requested: Path | None) -> Path:
    if requested is not None:
        return requested
    if ipa == RELEASE_IPA:
        return BUILD_DIR / DEFAULT_OUTPUT_NAME
    return BUILD_DIR / f"{ipa.stem}-local-unsigned.ipa"


def run(
    identity_folder: Path,
    ipa_path: Path | None = None,
    expected_sha256: str | None = None,
    output_path: Path | None = None,
) -> Path:
    if not identity_folder.is_dir():
        raise PackageError("本地身份目录不存在或不是文件夹")

    ipa = Path(ipa_path) if ipa_path is not None else RELEASE_IPA
    if not ipa.is_file():
        if ipa_path is None:
            raise PackageError("缺少已脱敏的发布 IPA：Release/CarWithin-1.5.31-niu-unsigned-sanitized.ipa")
        raise PackageError(f"输入 IPA 不存在或不可读：{ipa}")

    expected_hash: str | None
    if expected_sha256 is not None:
        expected_hash = expected_sha256.lower()
    elif ipa_path is None:
        expected_hash = RELEASE_SHA256
    else:
        expected_hash = None
    if expected_hash is not None and _sha256(ipa) != expected_hash:
        raise PackageError("输入 IPA 的 SHA-256 与预期不一致，拒绝处理")

    output = _output_for(ipa, Path(output_path) if output_path is not None else None)
    if output.exists():
        raise PackageError(f"输出文件已存在，拒绝覆盖：{output}")

    entries = _validate_identity(identity_folder)
    original_infos = _inspect_release(ipa, entries)

    created_build = not output.parent.exists()
    try:
        output.parent.mkdir(parents=True, exist_ok=True)
    except OSError:
        raise PackageError(f"无法创建本地构建目录 {output.parent}") from None

    temporary: Path | None = None
    try:
        try:
            handle, temporary_name = tempfile.mkstemp(
                prefix=".carwithin-local-", suffix=".ipa.tmp", dir=output.parent
            )
            os.close(handle)
        except OSError:
            raise PackageError("无法创建本地临时文件") from None
        temporary = Path(temporary_name)
        try:
            shutil.copyfile(ipa, temporary)
        except OSError:
            raise PackageError("无法复制输入 IPA 到本地临时文件") from None
        _append_entries(temporary, entries)
        _verify_package(temporary, original_infos, entries)
        _publish(temporary, output)
        return output
    finally:
        if temporary is not None:
            try:
                temporary.unlink()
            except OSError:
                pass
        if created_build:
            try:
                output.parent.rmdir()
            except OSError:
                pass


def main(argv: list[str] | None = None) -> int:
    _configure_output()
    parser = _Parser(
        prog="package_local_ipa.py",
        description=(
            "把本地 MFi 身份三件套注入已脱敏的未签名 CarWithin IPA。\n"
            "默认处理 Release/CarWithin-1.5.31-niu-unsigned-sanitized.ipa，\n"
            "也可用 --ipa 指定其它未签名 IPA（例如 CI 产出的\n"
            "CarWithin-NIU-<sha>-unsigned.ipa）。\n"
            "只读取身份目录中的 certificate.p7b、leaf.cer、private.x963；\n"
            "不联网、不签名、不修改原始 IPA。输出到 build/，且拒绝覆盖已有文件。"
        ),
        formatter_class=argparse.RawDescriptionHelpFormatter,
        add_help=False,
    )
    parser.add_argument(
        "-h",
        "--help",
        action="help",
        help="显示本帮助并退出",
    )
    parser.add_argument(
        "identity_dir",
        nargs="?",
        metavar="身份目录",
        help="包含 certificate.p7b、leaf.cer 和 private.x963 的本地文件夹",
    )
    parser.add_argument(
        "--ipa",
        metavar="路径",
        help="待注入的未签名 IPA；默认使用 Release/ 内置的 1.5.31 发布包",
    )
    parser.add_argument(
        "--sha256",
        metavar="HEX",
        help="校验输入 IPA 的 SHA-256；默认使用内置发布包的哈希，其它 IPA 不校验",
    )
    args = parser.parse_args(argv)

    if args.identity_dir is None:
        parser.print_usage(sys.stderr)
        print("错误：必须提供本地身份目录。", file=sys.stderr)
        return 2

    try:
        output = run(
            Path(args.identity_dir),
            Path(args.ipa) if args.ipa else None,
            args.sha256,
        )
    except PackageError as exc:
        print(f"错误：{exc}", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        print("错误：操作已取消。", file=sys.stderr)
        return 130
    except Exception:
        print("错误：打包失败，未生成输出。", file=sys.stderr)
        return 1

    print(output)
    return 0


if __name__ == "__main__":
    sys.exit(main())
