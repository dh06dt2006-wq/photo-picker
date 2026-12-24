"""Khoá mạng: mã Python của app chỉ được nói chuyện với chính máy này.

Ngoại lệ duy nhất là lúc tải model, và chỉ trong luồng đang tải. Nhờ vậy nếu một thư viện
nào đó (hay một lỗi trong app) cố gửi dữ liệu ra ngoài thì lệnh gọi bị chặn ngay.
"""
import contextlib
import ipaddress
import sys
import threading

_state = threading.local()
_installed = False


def _is_local(host):
    if host in (None, "", "localhost", b"localhost"):
        return True
    try:
        return ipaddress.ip_address(host.decode() if isinstance(host, bytes) else host).is_loopback
    except ValueError:
        return False


def _hook(event, args):
    if not event.startswith("socket.") or getattr(_state, "open", False):
        return
    if event in ("socket.connect", "socket.sendto", "socket.sendmsg"):
        address = args[1]
        if not isinstance(address, tuple):  # socket nội bộ của hệ điều hành
            return
        host = address[0]
    elif event in ("socket.getaddrinfo", "socket.gethostbyname", "socket.gethostbyaddr"):
        host = args[0]
    else:
        return
    if not _is_local(host):
        raise PermissionError("Đã chặn một kết nối ra ngoài máy.")


def install():
    global _installed
    if not _installed:
        _installed = True
        sys.addaudithook(_hook)


@contextlib.contextmanager
def allow_download():
    _state.open = True
    try:
        yield
    finally:
        _state.open = False
