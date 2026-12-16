#!/usr/bin/env python3
"""测试腾讯云 coturn UDP 3478 STUN Binding 与 UDP 中继端口可达性。"""
import os
import socket
import struct
import sys

SERVER = "123.207.233.249"
PORT = 3478
MAGIC = 0x2112A442


def stun_binding(sock, server, port):
    txid = os.urandom(12)
    req = struct.pack(">HHI", 0x0001, 0, MAGIC) + txid
    sock.sendto(req, (server, port))
    data, addr = sock.recvfrom(2048)
    mtype, mlen, magic = struct.unpack(">HHI", data[:8])
    if mtype != 0x0101:
        raise RuntimeError(f"unexpected type {mtype:#x}")
    off = 20
    mapped = None
    while off + 4 <= 8 + mlen:
        atype, alen = struct.unpack(">HH", data[off:off + 4])
        val = data[off + 4:off + 4 + alen]
        if atype == 0x0020:  # XOR-MAPPED-ADDRESS
            fam = val[1]
            xport = struct.unpack(">H", val[2:4])[0] ^ (MAGIC >> 16)
            if fam == 1:
                xip = struct.unpack(">I", val[4:8])[0] ^ MAGIC
                ip = socket.inet_ntoa(struct.pack(">I", xip))
            else:
                xip = bytes(a ^ b for a, b in zip(val[4:20], (MAGIC.to_bytes(4, "big") + txid)))
                ip = socket.inet_ntop(socket.AF_INET6, xip)
            mapped = (ip, xport)
        off += 4 + alen + ((4 - alen % 4) % 4)
    return mapped, addr


def main():
    for name, fam, dst in [
        ("UDP 3478 (IPv4)", socket.AF_INET, (SERVER, PORT)),
    ]:
        s = socket.socket(fam, socket.SOCK_DGRAM)
        s.settimeout(5)
        try:
            mapped, addr = stun_binding(s, *dst)
            print(f"[OK] {name}: reply from {addr[0]}:{addr[1]} mapped={mapped[0]}:{mapped[1]}")
        except Exception as e:
            print(f"[FAIL] {name}: {e}")
        finally:
            s.close()

    # TURN over UDP 3478 可达性：发送 Allocate（无凭据应收到 401 挑战，说明 UDP TURN 端口已通）
    txid = os.urandom(12)
    # Allocate request: type 0x0003, + REQUESTED-TRANSPORT(0x0019) UDP(17)
    attr = struct.pack(">HHBBH", 0x0019, 4, 17, 0, 0)
    req = struct.pack(">HHI", 0x0003, len(attr), MAGIC) + txid + attr
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(5)
    try:
        s.sendto(req, (SERVER, PORT))
        data, addr = s.recvfrom(2048)
        mtype = struct.unpack(">H", data[:2])[0]
        print(f"[OK] TURN Allocate(UDP 3478): reply type={mtype:#x} from {addr}")
    except Exception as e:
        print(f"[FAIL] TURN Allocate(UDP 3478): {e}")
    finally:
        s.close()

    # TLS 5349 问候
    try:
        s = socket.create_connection((SERVER, 5349), timeout=5)
        print("[OK] TCP 5349 reachable")
        s.close()
    except Exception as e:
        print(f"[FAIL] TCP 5349: {e}")


if __name__ == "__main__":
    sys.exit(main())
