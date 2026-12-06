"""
uart_test.py - ECE 544 UART protocol test for uart_app

Sends framed COMMAND and DATA packets to the Nexys A7 over COM5 and checks
the RESPONSE / DATA frames that come back.

Frame format (both directions):
    SYNC(0xA5) | TYPE | LEN_LO | LEN_HI | PAYLOAD | CHECKSUM
    CHECKSUM = XOR of TYPE, LEN_LO, LEN_HI and every PAYLOAD byte

Run from the sw\\tools folder:
    python uart_test.py
"""

import random
import time
import serial

PORT = "/dev/ttyUSB1"       # change if Device Manager shows a different COM number
BAUD = 921600      # must match C_BAUDRATE in scripts/gen_bd.tcl

SYNC = 0xA5
CMD, DATA, RESP = 0x01, 0x02, 0x03


def build_frame(ftype, payload):
    """Encode one frame with a correct checksum."""
    payload = [b & 0xFF for b in payload]  # signed kernel coefficients as two's complement
    n = len(payload)
    chk = ftype ^ (n & 0xFF) ^ (n >> 8)
    for b in payload:
        chk ^= b
    return bytes([SYNC, ftype, n & 0xFF, n >> 8]) + bytes(payload) + bytes([chk])


def read_frame(ser, timeout=2.0):
    """
    Return (type, payload) for the next valid frame, or None if no valid
    frame arrives before the timeout. Bytes before SYNC (for example the
    boot banner text) are skipped.
    """
    end = time.time() + timeout
    while time.time() < end:
        b = ser.read(1)
        if b and b[0] == SYNC:
            break
    else:
        return None

    hdr = ser.read(3)
    if len(hdr) < 3:
        return None
    ftype, len_lo, len_hi = hdr[0], hdr[1], hdr[2]
    n = len_lo | (len_hi << 8)

    rest = ser.read(n + 1)
    if len(rest) < n + 1:
        return None
    payload, chk = rest[:n], rest[n]

    calc = ftype ^ len_lo ^ len_hi
    for b in payload:
        calc ^= b
    if calc != chk:
        return None
    return ftype, payload


def expect_response(ser, name, cmd_payload, expected):
    """Send one COMMAND frame and check the RESPONSE payload."""
    ser.reset_input_buffer()
    ser.write(build_frame(CMD, cmd_payload))
    resp = read_frame(ser)
    ok = resp is not None and resp[0] == RESP and resp[1] == bytes(expected)
    print(f"[{'PASS' if ok else 'FAIL'}] {name}: got {resp}")
    return ok


def data_send(ser, name, pixels, expected_status):
    """Send one DATA chunk of RGB pixels and check the RESPONSE [0x20][status]."""
    ser.reset_input_buffer()
    ser.write(build_frame(DATA, bytes(pixels)))
    resp = read_frame(ser)
    ok = resp is not None and resp[0] == RESP and resp[1] == bytes([0x20, expected_status])
    print(f"[{'PASS' if ok else 'FAIL'}] {name}: got {resp}")
    return ok


def frame_read_test(ser, name, index, count, expected_pixels):
    """Send FRAME_READ and check the DATA reply holds expected_pixels (RGB bytes)."""
    ser.reset_input_buffer()
    ser.write(build_frame(CMD, [0x16, index & 0xFF, (index >> 8) & 0xFF, (index >> 16) & 0xFF, count]))
    resp = read_frame(ser)
    ok = resp is not None and resp[0] == DATA and resp[1] == bytes(expected_pixels)
    print(f"[{'PASS' if ok else 'FAIL'}] {name}: got {resp}")
    return ok


def bad_checksum_test(ser):
    """A frame with a wrong checksum must be ignored: no reply."""
    ser.reset_input_buffer()
    ser.write(bytes([0xA5, 0x01, 0x01, 0x00, 0x01, 0x00]))  # checksum should be 0x01
    resp = read_frame(ser, timeout=1.0)
    ok = resp is None
    print(f"[{'PASS' if ok else 'FAIL'}] bad checksum ignored: got {resp}")
    return ok


DATA_MAX_PIXELS = 85
READ_MAX_PIXELS = 63

IDENTITY = (0, 0, 0, 0, 1, 0, 0, 0, 0)
SOBEL_GX = (-1, 0, 1, -2, 0, 2, -1, 0, 1)
SOBEL_GY = (-1, -2, -1, 0, 0, 0, 1, 2, 1)

# Defaults match the firmware boot settings (RGB weights and threshold are overridden per case).
DEFAULT_CFG = {
    "rgb": (77, 150, 29),
    "threshold": 128,
    "pre_grey": False,
    "pre_thresh": False,
    "spatial": 0,            # 0 none, 1 Sobel, 2 convolution
    "post_grey": False,
    "post_thresh": False,
    "kernel": IDENTITY,
    "shift": 0,
}


def pipeline_byte(cfg):
    """Encode the pipeline in the HIP OPS layout used by SET_PIPELINE."""
    return ((0x01 if cfg["pre_grey"] else 0) |
            (0x02 if cfg["pre_thresh"] else 0) |
            (cfg["spatial"] << 2) |
            (0x10 if cfg["post_grey"] else 0) |
            (0x20 if cfg["post_thresh"] else 0))


def _point(px, cfg, grey, thresh):
    """Greyscale and/or threshold one RGB pixel (pt_op_transform)."""
    if grey:
        w = cfg["rgb"]
        g = min(255, (px[0] * w[0] + px[1] * w[1] + px[2] * w[2]) >> 8)
        if thresh:
            v = 255 if g > cfg["threshold"] else 0
            return (v, v, v)
        return (g, g, g)
    if thresh:
        return tuple(255 if c > cfg["threshold"] else 0 for c in px)
    return tuple(px)


def _mirror(i, n):
    """Mirror-101 border index; a 1-pixel axis always reads the center."""
    if n == 1:
        return 0
    if i < 0:
        return -i
    if i >= n:
        return 2 * (n - 1) - i
    return i


def _window(plane, w, h, x, y):
    """Row-major 3x3 window around (x, y)."""
    return [plane[_mirror(y + dy, h) * w + _mirror(x + dx, w)]
            for dy in (-1, 0, 1) for dx in (-1, 0, 1)]


def _conv(win, kernel, shift):
    """True convolution (kernel flipped 180 degrees); negatives clamp to 0, then shift and clamp to 255."""
    s = sum(c * k for c, k in zip(win, reversed(kernel)))
    return 0 if s < 0 else min(255, s >> shift)


def _sobel(win, shift):
    """Sobel magnitude: max + 3/8 min of |gx| and |gy|, clamped to 255."""
    gx = abs(sum(c * k for c, k in zip(win, SOBEL_GX))) >> shift
    gy = abs(sum(c * k for c, k in zip(win, SOBEL_GY))) >> shift
    hi, lo = max(gx, gy), min(gx, gy)
    return min(255, hi + (lo >> 2) + (lo >> 3))


def golden_frame(pixels, w, h, cfg):
    """Expected output pixels in raster order for one frame."""
    stage = [_point(px, cfg, cfg["pre_grey"], cfg["pre_thresh"]) for px in pixels]
    if cfg["spatial"] == 0:
        out = stage
    else:
        if cfg["spatial"] == 1:
            fn = lambda win: _sobel(win, cfg["shift"])
        else:
            fn = lambda win: _conv(win, cfg["kernel"], cfg["shift"])
        out_planes = []
        for c in range(3):
            plane = [p[c] for p in stage]
            out_planes.append([fn(_window(plane, w, h, x, y))
                               for y in range(h) for x in range(w)])
        out = list(zip(*out_planes))
    # The post stage is forced off with convolution in hardware.
    if cfg["spatial"] != 2:
        out = [_point(px, cfg, cfg["post_grey"], cfg["post_thresh"]) for px in out]
    return out


# Each case overrides DEFAULT_CFG fields.
GOLDEN_CASES = [
    ("passthrough", {}),
    ("greyscale", {"pre_grey": True}),
    ("threshold grey", {"pre_grey": True, "pre_thresh": True}),
    ("threshold per channel", {"pre_thresh": True}),
    ("sobel", {"spatial": 1}),
    ("sobel + post grey", {"spatial": 1, "post_grey": True}),
    ("sobel + post threshold", {"spatial": 1, "post_thresh": True}),
    ("conv identity", {"spatial": 2}),
    ("conv box shift 4", {"spatial": 2, "kernel": (1,) * 9, "shift": 4}),
    ("conv laplacian", {"spatial": 2, "kernel": (0, -1, 0, -1, 4, -1, 0, -1, 0)}),
    ("grey + conv", {"pre_grey": True, "spatial": 2,
                     "kernel": (1, 0, -1, 2, 0, -2, 1, 0, -1), "shift": 2}),
    ("full chain", {"pre_grey": True, "pre_thresh": True, "spatial": 1,
                    "post_grey": True, "post_thresh": True}),
]


def make_image(w, h, seed):
    rng = random.Random(seed)
    return [(rng.randrange(256), rng.randrange(256), rng.randrange(256)) for _ in range(w * h)]


def golden_case(ser, name, w, h, pixels, cfg):
    """Configure, send a frame, process it, and compare every read-back pixel to the model."""
    ok = expect_response(ser, f"{name}: rgb", [0x11, *cfg["rgb"]], [0x11, 0x00])
    ok &= expect_response(ser, f"{name}: threshold", [0x10, cfg["threshold"]], [0x10, 0x00])
    ok &= expect_response(ser, f"{name}: kernel", [0x17, *cfg["kernel"], cfg["shift"]], [0x17, 0x00])
    ok &= expect_response(ser, f"{name}: pipeline", [0x18, pipeline_byte(cfg)], [0x18, 0x00])
    ok &= expect_response(ser, f"{name}: size", [0x13, w & 0xFF, w >> 8, h & 0xFF, h >> 8], [0x13, 0x00])
    ok &= expect_response(ser, f"{name}: frame begin", [0x14], [0x14, 0x00])
    for start in range(0, len(pixels), DATA_MAX_PIXELS):
        chunk = pixels[start:start + DATA_MAX_PIXELS]
        ok &= data_send(ser, f"{name}: data at pixel {start}", [c for px in chunk for c in px], 0x00)
    ok &= expect_response(ser, f"{name}: frame process", [0x15], [0x15, 0x00])
    expected = [c for px in golden_frame(pixels, w, h, cfg) for c in px]
    for start in range(0, w * h, READ_MAX_PIXELS):
        count = min(READ_MAX_PIXELS, w * h - start)
        ok &= frame_read_test(ser, f"{name}: read at pixel {start}", start, count,
                              expected[3 * start:3 * (start + count)])
    return bool(ok)


# Distinct taps: any axis flip, transpose, or 180 rotation changes the output.
ORIENTATION_KERNEL = (1, 2, 3, 4, 5, 6, 7, 8, 9)


def orientation_test(ser):
    """Single bright corner pixel on a 3x3 frame: output reveals the kernel orientation."""
    pixels = [(0, 0, 0)] * 9
    pixels[0] = (10, 10, 10)
    cfg = dict(DEFAULT_CFG, spatial=2, kernel=ORIENTATION_KERNEL, shift=0)
    return golden_case(ser, "conv orientation 3x3", 3, 3, pixels, cfg)


def golden_tests(ser):
    results = []
    for w, h in [(7, 5), (2, 1)]:
        pixels = make_image(w, h, seed=w * 10 + h)
        for name, overrides in GOLDEN_CASES:
            cfg = dict(DEFAULT_CFG, **overrides)
            results.append(golden_case(ser, f"{name} {w}x{h}", w, h, pixels, cfg))
    return results


def main():
    with serial.Serial(PORT, BAUD, bytesize=serial.EIGHTBITS,
                       parity=serial.PARITY_NONE, stopbits=serial.STOPBITS_ONE, timeout=5) as ser:
        time.sleep(0.5)
        results = [expect_response(ser, "ping", [0x01], [0x01, 0x00])]
        if not results[0]:
            print("\nNo PING reply, aborting.")
            return
        results += [
            expect_response(ser, "set threshold 0x80",    [0x10, 0x80],             [0x10, 0x00]),
            expect_response(ser, "set RGB 10,20,30",      [0x11, 0x10, 0x20, 0x30], [0x11, 0x00]),
            expect_response(ser, "set pipeline greyscale", [0x18, 0x01],           [0x18, 0x00]),
            expect_response(ser, "pipeline spatial 3 (bad)", [0x18, 0x0C],         [0x18, 0x03]),
            expect_response(ser, "ping with extra byte",  [0x01, 0x00],             [0x01, 0x01]),
            expect_response(ser, "unknown opcode 0x7F",   [0x7F],                   [0x7F, 0x02]),
            expect_response(ser, "pipeline passthrough", [0x18, 0x00],             [0x18, 0x00]),
            expect_response(ser, "set size 1x1 (clears frame state)", [0x13, 0x01, 0x00, 0x01, 0x00], [0x13, 0x00]),
            expect_response(ser, "frame read before processed", [0x16, 0x00, 0x00, 0x00, 0x01], [0x16, 0x05]),
            expect_response(ser, "set size 0x0 (bad arg)", [0x13, 0x00, 0x00, 0x00, 0x00], [0x13, 0x03]),
            expect_response(ser, "set size 2x1",          [0x13, 0x02, 0x00, 0x01, 0x00], [0x13, 0x00]),
            data_send(ser, "data before frame begin (bad state)", [0xFF, 0x00, 0x00], 0x05),
            expect_response(ser, "frame begin",           [0x14],                   [0x14, 0x00]),
            expect_response(ser, "frame process, frame empty (bad state)", [0x15],  [0x15, 0x05]),
            data_send(ser, "data odd length (bad length)", [0x10, 0x20], 0x01),
            data_send(ser, "data 2 pixels",              [0x10, 0x20, 0x30, 0x40, 0x50, 0x60], 0x00),
            expect_response(ser, "frame process (2x1)",   [0x15],                   [0x15, 0x00]),
            data_send(ser, "data after processed (bad state)", [0x00, 0x00, 0x00], 0x05),
            frame_read_test(ser, "frame read 2 pixels",   0, 2, [0x10, 0x20, 0x30, 0x40, 0x50, 0x60]),
            expect_response(ser, "frame read past end (bad arg)", [0x16, 0x01, 0x00, 0x00, 0x02], [0x16, 0x03]),
            expect_response(ser, "set kernel (box, shift 0)", [0x17, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0x00], [0x17, 0x00]),
            expect_response(ser, "set kernel shift 9 (bad arg)", [0x17, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0x09], [0x17, 0x03]),
            bad_checksum_test(ser),
        ]
        results += golden_tests(ser)
        results.append(orientation_test(ser))
    print(f"\n{sum(results)}/{len(results)} tests passed")


if __name__ == "__main__":
    main()