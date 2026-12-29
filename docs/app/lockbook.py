"""
lockbook - 비밀번호 잠금용 암호화 (AES-256-GCM, 윈도우 내장 CNG 사용)

이북은 정적 파일이라 서버가 비밀번호를 검사해 줄 수 없다. 창만 띄워 가리면 이미지
주소를 직접 열어 그대로 볼 수 있으므로, 쪽 이미지·목차·검색 글자를 전부 암호화해
두고 방문자 브라우저가 비밀번호로 풀어서 보여 준다(viewer.js의 '잠금' 절).

파이썬 표준 라이브러리에는 AES가 없다. 별도 패키지를 설치하게 하면 직원 컴퓨터마다
설치 실패가 생길 수 있어, 윈도우에 원래 들어 있는 bcrypt.dll을 불러 쓴다.
"""
from __future__ import annotations

import base64
import ctypes
import hashlib
import json
import os
import sys
import unicodedata
from pathlib import Path

ITERATIONS = 600_000        # PBKDF2 반복 횟수. 비밀번호를 하나씩 대입하는 공격을 늦춘다
MIN_LENGTH = 4


def normalize(password: str) -> str:
    """앞뒤 공백을 떼고 한글 표기를 통일한다. viewer.js와 똑같아야 한다."""
    return unicodedata.normalize("NFC", password).strip()


def derive_key(password: str, salt: bytes, iterations: int = ITERATIONS) -> bytes:
    return hashlib.pbkdf2_hmac("sha256", normalize(password).encode("utf-8"),
                               salt, iterations, 32)


class _AuthInfo(ctypes.Structure):
    """BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO"""
    _fields_ = [
        ("cbSize", ctypes.c_ulong), ("dwInfoVersion", ctypes.c_ulong),
        ("pbNonce", ctypes.c_void_p), ("cbNonce", ctypes.c_ulong),
        ("pbAuthData", ctypes.c_void_p), ("cbAuthData", ctypes.c_ulong),
        ("pbTag", ctypes.c_void_p), ("cbTag", ctypes.c_ulong),
        ("pbMacContext", ctypes.c_void_p), ("cbMacContext", ctypes.c_ulong),
        ("cbAAD", ctypes.c_ulong), ("cbData", ctypes.c_ulonglong),
        ("dwFlags", ctypes.c_ulong),
    ]


def _check(status: int, what: str) -> None:
    if status != 0:
        raise OSError(f"암호화 실패: {what} (0x{status & 0xFFFFFFFF:08X})")


class WrongPassword(ValueError):
    """인증값이 맞지 않는다. 비밀번호가 틀렸거나 파일이 바뀐 것이다."""


def aes_gcm_encrypt(key: bytes, iv: bytes, data: bytes, aad: bytes = b"") -> bytes:
    """암호문 뒤에 16바이트 인증값을 붙여 돌려준다 (브라우저 WebCrypto와 같은 배치)."""
    return _aes_gcm(key, iv, data, aad, None)


def aes_gcm_decrypt(key: bytes, iv: bytes, data: bytes, aad: bytes = b"") -> bytes:
    """aes_gcm_encrypt가 만든 것을 되돌린다. 키가 다르면 WrongPassword."""
    return _aes_gcm(key, iv, data[:-16], aad, data[-16:])


def _aes_gcm(key: bytes, iv: bytes, data: bytes, aad: bytes, given: bytes | None) -> bytes:
    """given(인증값)이 있으면 풀고, 없으면 잠근다."""
    if sys.platform != "win32":
        raise OSError("비밀번호 잠금은 윈도우에서만 만들 수 있습니다.")
    dll = ctypes.WinDLL("bcrypt")
    vp, ul = ctypes.c_void_p, ctypes.c_ulong
    dll.BCryptOpenAlgorithmProvider.argtypes = [vp, ctypes.c_wchar_p, ctypes.c_wchar_p, ul]
    dll.BCryptSetProperty.argtypes = [vp, ctypes.c_wchar_p, vp, ul, ul]
    dll.BCryptGenerateSymmetricKey.argtypes = [vp, vp, vp, ul, vp, ul, ul]
    work = dll.BCryptEncrypt if given is None else dll.BCryptDecrypt
    work.argtypes = [vp, vp, ul, vp, vp, ul, vp, ul, vp, ul]
    dll.BCryptDestroyKey.argtypes = [vp]
    dll.BCryptCloseAlgorithmProvider.argtypes = [vp, ul]

    alg, hkey = vp(), vp()
    _check(dll.BCryptOpenAlgorithmProvider(ctypes.byref(alg), "AES", None, 0), "AES 열기")
    try:
        mode = ctypes.create_unicode_buffer("ChainingModeGCM")
        _check(dll.BCryptSetProperty(alg, "ChainingMode", mode, ctypes.sizeof(mode), 0), "GCM 설정")
        _check(dll.BCryptGenerateSymmetricKey(alg, ctypes.byref(hkey), None, 0,
                                              key, len(key), 0), "키 만들기")
        nonce = ctypes.create_string_buffer(iv, len(iv))
        auth = ctypes.create_string_buffer(aad, max(1, len(aad)))
        tag = ctypes.create_string_buffer(given or b"", 16)
        info = _AuthInfo()
        info.cbSize, info.dwInfoVersion = ctypes.sizeof(_AuthInfo), 1
        info.pbNonce, info.cbNonce = ctypes.addressof(nonce), len(iv)
        if aad:
            info.pbAuthData, info.cbAuthData = ctypes.addressof(auth), len(aad)
        info.pbTag, info.cbTag = ctypes.addressof(tag), 16
        out = ctypes.create_string_buffer(max(1, len(data)))
        n = ul()
        status = work(hkey, data, len(data), ctypes.byref(info), None, 0,
                      out, len(data), ctypes.byref(n), 0)
        if given is not None and status & 0xFFFFFFFF == 0xC000A002:     # STATUS_AUTH_TAG_MISMATCH
            raise WrongPassword("비밀번호가 맞지 않습니다.")
        _check(status, "암호화" if given is None else "풀기")
        return out.raw[:n.value] + (tag.raw if given is None else b"")
    finally:
        if hkey:
            dll.BCryptDestroyKey(hkey)
        dll.BCryptCloseAlgorithmProvider(alg, 0)


def seal(key: bytes, name: str, data: bytes) -> bytes:
    """iv(12) + 암호문 + 인증값(16). name을 함께 묶어 파일끼리 바꿔치기하지 못하게 한다."""
    iv = os.urandom(12)         # 같은 키로 iv가 겹치면 안 되므로 매번 새로 뽑는다
    return iv + aes_gcm_encrypt(key, iv, data, name.encode("utf-8"))


def seal_bytes(key: bytes, name: str, data: bytes, dst: Path) -> None:
    text = base64.b64encode(seal(key, name, data)).decode("ascii")
    dst.write_text(f'EBOOK_PAGE("{name}","{text}");', encoding="ascii")


def seal_file(key: bytes, name: str, path: Path) -> int:
    """그림을 암호화해 같은 이름의 .js로 바꿔 놓는다. 원본 그림은 지운다.

    브라우저는 더블클릭으로 연 페이지(file://)에서 다른 파일을 fetch로 읽지 못하게
    막지만 <script>는 허용한다. 그래서 용량이 조금 늘어도 글자로 바꿔 .js에 담는다.
    """
    dst = path.with_suffix(".js")
    seal_bytes(key, name, path.read_bytes(), dst)
    path.unlink()
    return dst.stat().st_size


def open_file(key: bytes, name: str, path: Path) -> bytes:
    """seal_file로 잠근 그림 한 장을 풀어 돌려준다. 파일은 그대로 둔다."""
    head, tail = f'EBOOK_PAGE("{name}","', '");'
    text = path.read_text(encoding="ascii").strip()
    if not (text.startswith(head) and text.endswith(tail)):
        raise OSError(f"잠긴 그림 파일이 아닙니다: {path.name}")
    raw = base64.b64decode(text[len(head):-len(tail)])
    return aes_gcm_decrypt(key, raw[:12], raw[12:], name.encode("utf-8"))


def seal_json(key: bytes, name: str, obj) -> str:
    raw = json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    return base64.b64encode(seal(key, name, raw)).decode("ascii")
