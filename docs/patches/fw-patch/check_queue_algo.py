"""Validate the alarm_queue packing/ring algorithm (mirrors the C code)."""
CAP, PER, REC = 168, 7, 8
SEQ_MAX = 0xFFFFFF

def pack(t, s, c, seq, ep):
    b = bytearray(REC)
    b[0] = 0x80 | (t & 3) | ((s & 1) << 2) | ((c & 3) << 3)
    b[1] = seq & 0xFF
    b[2] = (seq >> 8) & 0xFF
    b[3] = (seq >> 16) & 0xFF
    b[4:8] = ep.to_bytes(4, "little")
    return b

def unpack(b):
    if not (b[0] & 0x80):
        return None
    t = b[0] & 3
    if t < 1 or t > 3:
        return None
    seq = b[1] | (b[2] << 8) | (b[3] << 16)
    if seq == 0 or seq > SEQ_MAX:
        return None
    ep = int.from_bytes(b[4:8], "little")
    if ep > 4102444800:
        return None
    return (t, (b[0] >> 2) & 1, (b[0] >> 3) & 3, seq, ep)

# 1) 全组合 roundtrip
for t in (1, 2, 3):
    for s in (0, 1):
        for c in (0, 1, 2, 3):
            for seq in (1, 2, 255, 65535, SEQ_MAX):
                for ep in (0, 1700000000):
                    assert unpack(pack(t, s, c, seq, ep)) == (t, s, c, seq, ep), (t, s, c, seq, ep)

# 2) 空白 flash（0xFF）必须被判为无效
assert unpack(bytearray([0xFF] * REC)) is None
# 全 0 也必须无效
assert unpack(bytearray(REC)) is None

# 3) 环形索引：push/pop 绕圈后，逻辑顺序与物理槽一致
head = 0
count = 0
items = []
seq = 0

def push():
    global head, count, seq
    if count >= CAP:
        return False
    seq = seq + 1 if seq < SEQ_MAX else 1
    idx = (head + count) % CAP
    items.append((idx, seq))
    count += 1
    return True

def pop():
    global head, count
    if count <= 0:
        return
    items.pop(0)
    head = (head + 1) % CAP
    count -= 1

for _ in range(CAP):
    assert push()
assert count == CAP and not push()

for _ in range(100):
    pop()
assert count == CAP - 100

for _ in range(100):
    assert push()
assert count == CAP

# 队列里 idx 必须等于 (head + i) % CAP
for i, (idx, _) in enumerate(items):
    assert idx == (head + i) % CAP, (i, idx, head)

# 4) 记录槽/偏移不越界
for idx in (0, 6, 7, 167):
    slot = idx // PER
    off = (idx % PER) * REC
    assert 0 <= slot < 24 and 0 <= off <= 48 and off + REC <= 56

print("ALARM QUEUE ALGORITHM: OK (roundtrip, garbage-reject, ring wrap, slot bounds)")
