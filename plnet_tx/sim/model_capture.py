#!/usr/bin/env python3
# model_capture.py -- bit-accurate software model of what plnet_tx emits on GMII.
#
# Why this exists: there is no RTL simulator on the authoring machines, so the
# testbench (tb_plnet_tx.v) cannot be run. This model reproduces the exact byte
# stream the RTL is specified to produce -- WJP1 header layout, chunk splitting,
# START/END flags, CRC32, Ethernet header and FCS -- in the same
# "EE" per-cycle capture format the testbench writes.
#
# Two uses:
#   1. It validates sim/plnet_ref_check.py itself: if the checker rejects a
#      capture that is correct by construction, the checker is wrong.
#   2. It is the expected output for the RTL simulation. When a simulator is
#      finally available, any difference between this capture and the RTL's
#      capture localises the RTL defect.
#
# The WJP1 contract is not re-derived here: HEADER/CHUNK/zlib.crc32 are taken
# from pl_jpeg_protocol.py so the model and the receiver share one source.
#
# Usage:
#   python model_capture.py --input test_frame.hex --config test_config.json \
#                           --capture gmii_capture.hex
import argparse, json, struct, sys, zlib

def load_protocol(path_dir):
    sys.path.insert(0, path_dir)
    import pl_jpeg_protocol as p
    return p

def build_capture(original, cfg, proto, ifg=12):
    HEADER = proto.HEADER
    CHUNK  = cfg.get("chunk", proto.CHUNK)
    session, fid = cfg["session"], cfg.get("frame_id", 0)
    width, height = cfg["width"], cfg["height"]
    dst = bytes.fromhex(cfg["dst_mac"]); src = bytes.fromhex(cfg["src_mac"])
    eth_type = cfg["eth_type"]

    lines = []                      # "EE" per clock, E=tx_en
    def idle(n):
        for _ in range(n):
            lines.append((0, 0x00))
    def frame(fr):
        crc = zlib.crc32(fr) & 0xFFFFFFFF          # == ~running, IEEE 802.3 FCS
        fcs = crc.to_bytes(4, "little")
        for b in fr + fcs:
            lines.append((1, b))

    total_bytes = len(original)
    offset = 0
    while True:
        count = min(CHUNK, total_bytes - offset)
        last = (offset + count == total_bytes)
        flags = (proto.START if offset == 0 else 0) | (proto.END if last else 0)
        pkt_total = (offset + count) if last else 0
        body = original[offset:offset + count]
        hdr = HEADER.pack(b"WJP1", 1, flags, 40, session, fid, offset,
                          pkt_total, count, width, height, 0,
                          zlib.crc32(body) & 0xFFFFFFFF, b"JPEG")
        fr = dst + src + struct.pack("!H", eth_type) + hdr + body
        if len(fr) < 60:                            # pad to minimum Ethernet size
            fr = fr + bytes(60 - len(fr))
        idle(ifg)
        frame(fr)
        offset += count
        if last:
            break
    idle(ifg)
    return lines

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--input", required=True)
    ap.add_argument("--config", required=True)
    ap.add_argument("--capture", required=True)
    ap.add_argument("--protocol", default="repos/fmql30tai-sdi-npu-face-recognition/"
                                         "FMQL30TAI-Install/source/lan_stream")
    ap.add_argument("--ifg", type=int, default=12)
    a = ap.parse_args()

    proto = load_protocol(a.protocol)
    cfg = json.load(open(a.config, encoding="utf-8"))
    original = bytes(int(l.strip(), 16) for l in open(a.input, encoding="utf-8") if l.strip())

    lines = build_capture(original, cfg, proto, a.ifg)
    with open(a.capture, "w", encoding="ascii", newline="\n") as f:
        for en, val in lines:
            f.write("%01x%02x\n" % (en, val))
    frames = sum(1 for i, (en, _) in enumerate(lines) if en and (i == 0 or lines[i-1][0] == 0))
    print(f"[model] {len(original)} bytes -> {frames} Ethernet frame(s), "
          f"{len(lines)} clock lines -> {a.capture}")

if __name__ == "__main__":
    main()
