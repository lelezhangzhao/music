import socket
import struct
import sys
import time

ports = {3478, 49160, 49161, 49200}
if len(sys.argv) > 1:
    ports = {int(x) for x in sys.argv[1].split(",")}
duration = 6.0
if len(sys.argv) > 2:
    duration = float(sys.argv[2])

s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.ntohs(3))
s.bind(("eth0", 0))
s.settimeout(0.5)
end = time.time() + duration
found = []
while time.time() < end:
    try:
        pkt, _ = s.recvfrom(65535)
    except socket.timeout:
        continue
    if len(pkt) < 34 or pkt[12:14] != b"\x08\x00":
        continue
    if pkt[23] != 17:
        continue
    ihl = (pkt[14] & 0x0F) * 4
    if len(pkt) < 14 + ihl + 4:
        continue
    src = socket.inet_ntoa(pkt[26:30])
    dst = socket.inet_ntoa(pkt[30:34])
    sport, dport = struct.unpack("!HH", pkt[14 + ihl : 14 + ihl + 4])
    if dport in ports:
        found.append((src, sport, dst, dport))
print("CAPTURED", found[:12], "total", len(found))
