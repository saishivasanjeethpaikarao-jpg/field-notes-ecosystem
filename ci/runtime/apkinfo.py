#!/usr/bin/env python3
"""Print sha256 of the APK and the SHA-256 of its first v2 signing certificate."""
import hashlib
import struct
import sys

d = open(sys.argv[1], 'rb').read()
print('apk_sha256', hashlib.sha256(d).hexdigest())
e = d.rfind(b'PK\x05\x06')
cd = struct.unpack('<I', d[e + 16:e + 20])[0]
assert d[cd - 16:cd] == b'APK Sig Block 42', 'no signing block'
sz = struct.unpack('<Q', d[cd - 24:cd - 16])[0]
blk = d[cd - sz:cd - 24]
p = 0
cert = None
while p < len(blk):
    ln = struct.unpack('<Q', blk[p:p + 8])[0]
    pid = struct.unpack('<I', blk[p + 8:p + 12])[0]
    val = blk[p + 12:p + 8 + ln]
    p += 8 + ln
    if pid == 0x7109871a:
        s = val[8:]
        sdl = struct.unpack('<I', s[:4])[0]
        sd = s[4:4 + sdl]
        dl = struct.unpack('<I', sd[:4])[0]
        o = 4 + dl
        o += 4
        c1 = struct.unpack('<I', sd[o:o + 4])[0]
        cert = sd[o + 4:o + 4 + c1]
print('signer_sha256', hashlib.sha256(cert).hexdigest() if cert else 'none')
