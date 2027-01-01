"""
Stub replacing pylibfdt (for Akatsuki)

acacia imports libfdt at startup, but only actually uses it to read a device tree (DTB).
x86_64 does not use a DTB, so it is enough for the import to succeed. Any attempt to read a DTB fails here.
For ARM / RISC-V boards, install the real pylibfdt.
"""


class FdtException(Exception):
    pass


class Fdt:
    def __init__(self, *args, **kwargs):
        raise FdtException("pylibfdt is not installed (stub). x86_64 does not need a DTB.")
