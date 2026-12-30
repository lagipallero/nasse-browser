"""AES-256-GCM (NIST SP 800-38D) in plain Python, as the standard library doesn't have it.

Only for settings files: a few kilobytes that this user encrypts or opens on their own computer. It's
slow (well under a megabyte per second) and makes no attempt to hide its timing, so don't use it for anything
that others can measure, such as network traffic."""
from __future__ import annotations

import hmac
import secrets


def _tables() -> tuple[list[int], list[list[int]]]:
    """The S-box, and SubBytes + MixColumns for each byte of a column."""
    exp, log = [0] * 512, [0] * 256
    x = 1
    for i in range(255):
        exp[i], log[x] = x, i
        x ^= (x << 1) ^ (0x11B if x & 0x80 else 0)      # times 3
        x &= 0xFF
    exp[255:510] = exp[:255]
    sbox = []
    for b in range(256):
        inv = exp[255 - log[b]] if b else 0
        s = 0x63
        for shift in range(5):
            s ^= (inv << shift | inv >> (8 - shift)) & 0xFF
        sbox.append(s)
    first = []
    for s in sbox:
        two = (s << 1) ^ (0x11B if s & 0x80 else 0)
        first.append(two << 24 | s << 16 | s << 8 | (two ^ s))
    rotated = [[(w >> 8 * r | w << (32 - 8 * r)) & 0xFFFFFFFF for w in first] for r in range(4)]
    return sbox, rotated


_SBOX, _T = _tables()


class _AES256:
    def __init__(self, key: bytes) -> None:
        if len(key) != 32:
            raise ValueError("The key must have 32 bytes.")
        w = [int.from_bytes(key[i:i + 4], "big") for i in range(0, 32, 4)]
        rcon = 1
        for i in range(8, 60):
            t = w[i - 1]
            if i % 8 == 0:
                t = self._sub((t << 8 | t >> 24) & 0xFFFFFFFF) ^ rcon << 24
                rcon <<= 1
            elif i % 8 == 4:
                t = self._sub(t)
            w.append(w[i - 8] ^ t)
        self.keys = w

    @staticmethod
    def _sub(t: int) -> int:
        return _SBOX[t >> 24] << 24 | _SBOX[t >> 16 & 255] << 16 | _SBOX[t >> 8 & 255] << 8 | _SBOX[t & 255]

    def block(self, data: bytes) -> bytes:
        k = self.keys
        s = [int.from_bytes(data[4 * i:4 * i + 4], "big") ^ k[i] for i in range(4)]
        t0, t1, t2, t3 = _T
        for r in range(4, 56, 4):
            s = [t0[s[i] >> 24] ^ t1[s[(i + 1) % 4] >> 16 & 255] ^ t2[s[(i + 2) % 4] >> 8 & 255]
                 ^ t3[s[(i + 3) % 4] & 255] ^ k[r + i] for i in range(4)]
        out = [(_SBOX[s[i] >> 24] << 24 | _SBOX[s[(i + 1) % 4] >> 16 & 255] << 16
                | _SBOX[s[(i + 2) % 4] >> 8 & 255] << 8 | _SBOX[s[(i + 3) % 4] & 255]) ^ k[56 + i] for i in range(4)]
        return b"".join(v.to_bytes(4, "big") for v in out)


def _ghash(h: int, *parts: bytes) -> int:
    y = 0
    for data in (*parts, b"".join((8 * len(p)).to_bytes(8, "big") for p in parts)):
        for i in range(0, len(data), 16):
            y ^= int.from_bytes(data[i:i + 16].ljust(16, b"\0"), "big")
            z, v = 0, h
            for bit in range(127, -1, -1):
                if y >> bit & 1:
                    z ^= v
                v = v >> 1 ^ (0xE1 << 120 if v & 1 else 0)
            y = z
    return y


def _crypt(aes: _AES256, nonce: bytes, data: bytes) -> bytes:
    out = bytearray()
    for i in range(0, len(data), 16):
        pad = aes.block(nonce + (i // 16 + 2).to_bytes(4, "big"))
        out += bytes(a ^ b for a, b in zip(data[i:i + 16], pad))
    return bytes(out)


def _tag(aes: _AES256, nonce: bytes, encrypted: bytes, extra: bytes) -> bytes:
    h = int.from_bytes(aes.block(bytes(16)), "big")
    mask = int.from_bytes(aes.block(nonce + b"\0\0\0\1"), "big")
    return (_ghash(h, extra, encrypted) ^ mask).to_bytes(16, "big")


def seal(key: bytes, data: bytes, extra: bytes) -> bytes:
    """Returns the nonce (12 bytes), the encrypted data and the tag (16 bytes) in one. `extra` isn't
    encrypted or included, but opening only works with the same."""
    aes, nonce = _AES256(key), secrets.token_bytes(12)
    encrypted = _crypt(aes, nonce, data)
    return nonce + encrypted + _tag(aes, nonce, encrypted, extra)


def unseal(key: bytes, sealed: bytes, extra: bytes) -> bytes:
    """Raises ValueError if the key or `extra` is wrong, or anything was changed."""
    if len(sealed) < 28:
        raise ValueError("Too short.")
    aes, nonce, encrypted = _AES256(key), sealed[:12], sealed[12:-16]
    if not hmac.compare_digest(_tag(aes, nonce, encrypted, extra), sealed[-16:]):
        raise ValueError("The tag doesn't match.")
    return _crypt(aes, nonce, encrypted)
