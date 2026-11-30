#!/usr/bin/env python3
# gen_test_jpeg -- produce a small valid baseline JPEG plus the hex/config files
# the testbench and the reference checker consume.
#
#   test_frame.bin     raw JPEG bytes (the input stream the RTL must fragment)
#   test_frame.hex     same bytes as one-hex-byte-per-line, for $readmemh
#   test_config.json   geometry/session/MACs/ethertype/chunk for both sides
import json
import sys

W, H = 192, 108
SESSION = 0x12345678
SRC_MAC = "aabbccddeeff"
DST_MAC = "112233445566"
ETH_TYPE = 0x88B5
CHUNK = 1400

def main(outdir: str = "."):
    from PIL import Image
    # deterministic gradient so the JPEG is non-trivial and repeatable
    img = Image.new("RGB", (W, H))
    px = img.load()
    for y in range(H):
        for x in range(W):
            px[x, y] = ((x * 255) // W, (y * 255) // H, (x + y) % 256)
    from io import BytesIO
    b = BytesIO()
    img.save(b, format="JPEG", quality=85)
    data = b.getvalue()
    open(f"{outdir}/test_frame.bin", "wb").write(data)
    with open(f"{outdir}/test_frame.hex", "w", encoding="utf-8") as f:
        for byte in data:
            f.write(f"{byte:02x}\n")
    open(f"{outdir}/test_frame.len", "w", encoding="utf-8").write(f"{len(data)}\n")
    cfg = {
        "width": W, "height": H, "session": SESSION,
        "src_mac": SRC_MAC, "dst_mac": DST_MAC,
        "eth_type": ETH_TYPE, "chunk": CHUNK,
    }
    open(f"{outdir}/test_config.json", "w", encoding="utf-8").write(
        json.dumps(cfg, indent=2))
    print(f"[gen] {len(data)} byte JPEG -> {outdir}/test_frame.bin/.hex, "
          f"config -> test_config.json")

if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else ".")
