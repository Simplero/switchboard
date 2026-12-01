# Prints the CRX3's public key (base64) whose extension ID matches the given ID.
import sys, struct, hashlib, base64
data = open(sys.argv[1], 'rb').read()
want = sys.argv[2]
assert data[:4] == b'Cr24' and struct.unpack('<I', data[4:8])[0] == 3
hlen = struct.unpack('<I', data[8:12])[0]
hdr = data[12:12 + hlen]
def varint(b, i):
    r = s = 0
    while True:
        c = b[i]; i += 1; r |= (c & 0x7f) << s; s += 7
        if not c & 0x80: return r, i
def fields(b):
    i = 0; out = []
    while i < len(b):
        k, i = varint(b, i); f, t = k >> 3, k & 7
        if t == 2:
            n, i = varint(b, i); out.append((f, b[i:i + n])); i += n
        elif t == 0:
            v, i = varint(b, i); out.append((f, v))
        else: raise SystemExit('wire type %d' % t)
    return out
def ext_id(key): return ''.join(chr(ord('a') + int(c, 16)) for c in hashlib.sha256(key).hexdigest()[:32])
for f, v in fields(hdr):
    if f in (2, 3):
        key = dict(fields(v)).get(1)
        if key and ext_id(key) == want: print(base64.b64encode(key).decode()); sys.exit(0)
sys.exit('no key for ' + want)
