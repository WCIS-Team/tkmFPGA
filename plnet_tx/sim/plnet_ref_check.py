#!/usr/bin/env python3
# plnet_ref_check -- offline self-check for the plnet_tx core.
#
# Consumes the GMII capture produced by tb_plnet_tx.v and validates it against
# the *real* reference model pl_jpeg_protocol.py (WJP1 HEADER/CHUNK/Reassembler),
# which is the bit-exact baseline used by the board receiver (receive_pl_jpeg.py).
# This is a receiver-side contract check: any frame the RTL emits must be
# reconstructible by the exact decoder the PS uses.
#
# Steps:
#   1. parse gmii_capture.hex  (lines of "EE" where E = tx_en, then txd[7:0])
#      into Ethernet frames, grouping runs of tx_en=1
#   2. per frame: verify FCS = ~CRC32(frame[0:-4]) (reflected, init 0xffffffff)
#      and ethertype 0x88B5, strip 14-byte L2 header
#   3. per packet: HEADER.unpack must satisfy the WJP1 contract, and
#      zlib.crc32(chunk) == crc
#   4. feed every packet to Reassembler and compare the reconstructed bytes
#      with the original input frame byte-for-byte
#
# Exit 0 on PASS, 1 on FAIL. Usage: python plnet_ref_check.py \
#     --capture gmii_capture.hex --input test_frame.hex --config test_config.json
import argparse, json, struct, sys, zlib, os

CRC32_INIT = 0xFFFFFFFF
CRC32_POLY = 0xEDB88320

def crc32_reflect(data: bytes) -> int:
    c = CRC32_INIT
    for b in data:
        c ^= b
        for _ in range(8):
            c = (c >> 1) ^ CRC32_POLY if (c & 1) else (c >> 1)
    return c  # running (no final invert)

def crc32_zlib(data: bytes) -> int:
    return zlib.crc32(data) & 0xFFFFFFFF

def parse_capture(path: str):
    """Return list of frames, each a list of bytes (tx_en=1 runs)."""
    frames, cur = [], []
    with open(path, "r", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            if len(line) < 3:
                continue
            en = int(line[0], 16) & 1
            txd = int(line[1:3], 16) & 0xFF
            if en:
                cur.append(txd)
            else:
                if cur:
                    frames.append(bytes(cur))
                    cur = []
    if cur:
        frames.append(bytes(cur))
    return frames

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--capture", required=True)
    ap.add_argument("--input", required=True)
    ap.add_argument("--config", required=True)
    ap.add_argument("--protocol", required=False,
                    default="repos/fmql30tai-sdi-npu-face-recognition/"
                            "FMQL30TAI-Install/source/lan_stream/pl_jpeg_protocol.py")
    ap.add_argument("--udp", action="store_true",
                    help="expect IPv4/UDP framing (USE_UDP=1) instead of bare L2 0x88B5")
    args = ap.parse_args()

    sys.path.insert(0, os.path.dirname(os.path.abspath(args.protocol)))
    from pl_jpeg_protocol import Reassembler, HEADER, CHUNK  # noqa: E402

    cfg = json.load(open(args.config, encoding="utf-8"))
    width, height = cfg["width"], cfg["height"]
    session = cfg["session"]
    src_mac = bytes.fromhex(cfg["src_mac"])
    dst_mac = bytes.fromhex(cfg["dst_mac"])
    eth_type = cfg["eth_type"]
    chunk = cfg.get("chunk", CHUNK)

    with open(args.input, "r", encoding="utf-8") as f:
        original = bytes(int(line.strip(), 16) for line in f if line.strip())
    print(f"[check] original frame: {len(original)} bytes, "
          f"{width}x{height}, session {session}, chunk {chunk}")

    frames = parse_capture(args.capture)
    print(f"[check] captured {len(frames)} Ethernet frames")

    reasm = Reassembler(session, width=width, height=height)
    packets_seen = 0
    completed = []
    for idx, fr in enumerate(frames):
        if len(fr) < 14 + 4:
            raise SystemExit(f"[FAIL] frame {idx} too short ({len(fr)} B)")
        l2, fcs = fr[0:14], fr[-4:]
        if l2[0:6] != dst_mac or l2[6:12] != src_mac:
            raise SystemExit(f"[FAIL] frame {idx} MAC mismatch")
        et = struct.unpack("!H", l2[12:14])[0]
        want_et = 0x0800 if args.udp else eth_type
        if et != want_et:
            raise SystemExit(f"[FAIL] frame {idx} ethertype 0x{et:04x} "
                             f"(want 0x{want_et:04x})")
        # FCS: ~running CRC over frame[0:-4], LSB-first byte order
        run = crc32_reflect(fr[0:-4])
        expect_fcs = bytes((0xFF ^ ((run >> (8 * k)) & 0xFF)) for k in range(4))
        if fcs != expect_fcs:
            raise SystemExit(f"[FAIL] frame {idx} FCS {fcs.hex()} != {expect_fcs.hex()}")
        # strip L2, then (optional) IPv4 + UDP headers to reach WJP1
        payload = fr[14:-4]
        if args.udp:
            if len(payload) < 28:
                raise SystemExit(f"[FAIL] frame {idx} UDP payload too short")
            ip, udp = payload[0:20], payload[20:28]
            if (ip[0] >> 4) != 4 or (ip[0] & 0x0F) != 5:
                raise SystemExit(f"[FAIL] frame {idx} IPv4 version/IHL "
                                 f"0x{ip[0]:02x} (want 0x45)")
            if ip[9] != 0x11:
                raise SystemExit(f"[FAIL] frame {idx} IPv4 protocol 0x{ip[9]:02x} (want 0x11)")
            # IPv4 header checksum: one's-complement sum over the 20-byte header == 0xffff
            csum = 0
            for k in range(0, 20, 2):
                csum += (ip[k] << 8) | ip[k+1]
            while csum >> 16:
                csum = (csum & 0xFFFF) + (csum >> 16)
            if (csum & 0xFFFF) != 0xFFFF:
                raise SystemExit(f"[FAIL] frame {idx} IPv4 checksum 0x{csum & 0xffff:04x}")
            udp_len = struct.unpack("!H", udp[4:6])[0]
            if udp_len != 8 + (len(payload) - 28):
                raise SystemExit(f"[FAIL] frame {idx} UDP length {udp_len} "
                                 f"!= {8 + (len(payload)-28)}")
            payload = payload[28:]
        # WJP1 header + chunk
        hdr = HEADER.unpack(payload[0:40])
        (magic, ver, flags, hlen, sess, fid, off, total, length, w, h,
         res, crc, fmt) = hdr
        body = payload[40:]
        if (magic, ver, hlen) != (b"WJP1", 1, 40):
            raise SystemExit(f"[FAIL] frame {idx} bad magic/version/hlen")
        if (sess, w, h, res, fmt) != (session, width, height, 0, b"JPEG"):
            raise SystemExit(f"[FAIL] frame {idx} header contract mismatch")
        if length != len(body):
            raise SystemExit(f"[FAIL] frame {idx} length {length} != body {len(body)}")
        if crc != zlib.crc32(body) & 0xFFFFFFFF:
            raise SystemExit(f"[FAIL] frame {idx} WJP1 crc mismatch "
                             f"(hdr 0x{crc:08x} vs 0x{zlib.crc32(body) & 0xffffffff:08x})")
        if off % chunk != 0 or off + length > len(original):
            raise SystemExit(f"[FAIL] frame {idx} offset bounds ({off},{length})")
        if (flags & 1) != (1 if off == 0 else 0):
            raise SystemExit(f"[FAIL] frame {idx} START flag mismatch")
        if (flags & 2) and total != off + length:
            raise SystemExit(f"[FAIL] frame {idx} END total mismatch")
        if not (flags & 2) and not (total == 0 and length == chunk):
            raise SystemExit(f"[FAIL] frame {idx} non-END total/length mismatch")
        packets_seen += 1
        result = reasm.feed(payload)
        if result is not None:
            completed.append(result)

    print(f"[check] packets verified: {packets_seen}")
    if not completed:
        raise SystemExit("[FAIL] no complete frame reconstructed")
    got = completed[-1]
    if got.jpeg != original:
        raise SystemExit("[FAIL] reconstructed JPEG differs from original "
                         f"({len(got.jpeg)} vs {len(original)} bytes)")
    if reasm.width != width or reasm.height != height:
        raise SystemExit(f"[FAIL] reconstructed geometry {reasm.width}x{reasm.height}"
                         f" != {width}x{height}")
    print(f"[PASS] {packets_seen} WJP1 packets -> {len(completed)} frame(s), "
          f"{len(original)} bytes bit-exact, {width}x{height}")

if __name__ == "__main__":
    main()
