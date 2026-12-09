"""
uart_test.py - ECE 544 UART protocol test for hip_app

Sends framed COMMAND and DATA packets to the Nexys A7 and checks the
RESPONSE / DATA frames that come back. DATA and FRAME_READ requests are
pipelined; --window 1 gives stop-and-wait.

Frame format (both directions):
    SYNC(0xA5) | TYPE | LEN_LO | LEN_HI | PAYLOAD | CHECKSUM
    CHECKSUM = XOR of TYPE, LEN_LO, LEN_HI and every PAYLOAD byte

Run from the sw\\tools folder:
    python uart_test.py
    python uart_test.py --only sobel --window 1
    python uart_test.py --mode bench --res 640x480 --repeat 3
    python uart_test.py --port /dev/ttyUSB1 --baud 921600
"""

import argparse
import random
import re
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


def expect_response(ser, name, cmd_payload, expected, timeout=2.0):
    """Send one COMMAND frame and check the RESPONSE payload."""
    ser.reset_input_buffer()
    ser.write(build_frame(CMD, cmd_payload))
    resp = read_frame(ser, timeout)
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
DATA_ACK = (RESP, bytes([0x20, 0x00]))


def data_wire_frames(pixels):
    """DATA frames for a list of RGB tuples, DATA_MAX_PIXELS per frame."""
    return [build_frame(DATA, [c for px in pixels[s:s + DATA_MAX_PIXELS] for c in px])
            for s in range(0, len(pixels), DATA_MAX_PIXELS)]


def read_wire_frames(total):
    """FRAME_READ commands covering pixels 0..total-1, READ_MAX_PIXELS per command."""
    frames = []
    for start in range(0, total, READ_MAX_PIXELS):
        count = min(READ_MAX_PIXELS, total - start)
        frames.append(build_frame(CMD, [0x16, start & 0xFF, (start >> 8) & 0xFF,
                                        (start >> 16) & 0xFF, count]))
    return frames


def pipeline_requests(ser, wire_frames, opts):
    """Send frames with at most opts.window unanswered; return one reply (or None) per frame, in order."""
    replies = []
    sent = 0
    while len(replies) < len(wire_frames):
        while sent < len(wire_frames) and sent - len(replies) < opts.window:
            ser.write(wire_frames[sent])
            sent += 1
        replies.append(read_frame(ser, opts.timeout))
    return replies


def read_reply_ok(reply, want_bytes):
    """True if reply is a DATA frame with exactly want_bytes as payload."""
    return reply is not None and reply[0] == DATA and reply[1] == want_bytes


def configure(ser, name, w, h, cfg):
    """Send SET_RGB, SET_THRESHOLD, SET_KERNEL, SET_PIPELINE, SET_SIZE and FRAME_BEGIN."""
    pipe = cfg.get("pipe", pipeline_byte(cfg))
    # Convert shift to a 2-byte integer scale
    scale = (1 << cfg["shift"]) - 1

    ok = expect_response(ser, f"{name}: rgb", [0x11, *cfg["rgb"]], [0x11, 0x00])
    ok &= expect_response(ser, f"{name}: threshold", [0x10, cfg["threshold"]], [0x10, 0x00])
    ok &= expect_response(ser, f"{name}: kernel", [0x17, *cfg["kernel"], *scale.to_bytes(2, "little", signed=True)], [0x17, 0x00])
    ok &= expect_response(ser, f"{name}: pipeline", [0x18, pipe], [0x18, 0x00])
    ok &= expect_response(ser, f"{name}: size", [0x13, w & 0xFF, w >> 8, h & 0xFF, h >> 8], [0x13, 0x00])
    ok &= expect_response(ser, f"{name}: frame begin", [0x14], [0x14, 0x00])
    return bool(ok)


def send_frame_data(ser, name, pixels, opts):
    """Pipeline all DATA frames and check every one is acknowledged with status OK."""
    ser.reset_input_buffer()
    replies = pipeline_requests(ser, data_wire_frames(pixels), opts)
    bad = [i for i, r in enumerate(replies) if r != DATA_ACK]
    if bad:
        print(f"[FAIL] {name}: {len(bad)} of {len(replies)} DATA frames not acked, "
              f"first is frame {bad[0]}: got {replies[bad[0]]}")
    else:
        print(f"[PASS] {name}: {len(replies)} DATA frames acked")
    return not bad


def read_frame_pixels(ser, name, expected, opts):
    """Pipeline FRAME_READ over all pixels and compare each reply to expected (list of RGB tuples)."""
    ser.reset_input_buffer()
    replies = pipeline_requests(ser, read_wire_frames(len(expected)), opts)
    bad = []
    for i, reply in enumerate(replies):
        start = i * READ_MAX_PIXELS
        want = bytes(c for px in expected[start:start + READ_MAX_PIXELS] for c in px)
        if not read_reply_ok(reply, want):
            bad.append((start, reply))
    if bad:
        start, reply = bad[0]
        print(f"[FAIL] {name}: {len(bad)} of {len(replies)} reads wrong, "
              f"first at pixel {start}: got {reply}")
    else:
        print(f"[PASS] {name}: {len(replies)} reads match")
    return not bad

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
    """Mirror-101 border index, reflected again on images narrower than the window
    (numpy "reflect"); a 1-pixel axis always reads the center."""
    if n == 1:
        return 0
    p = 2 * (n - 1)
    i %= p
    return p - i if i >= n else i


def _window(plane, w, h, x, y, size=3):
    """Row-major size x size window around (x, y)."""
    r = range(-(size // 2), size // 2 + 1)
    return [plane[_mirror(y + dy, h) * w + _mirror(x + dx, w)] for dy in r for dx in r]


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
            fn, size = (lambda win: _sobel(win, cfg["shift"])), 3
        else:
            fn, size = (lambda win: _conv(win, cfg["kernel"], cfg["shift"])), 5 if len(cfg["kernel"]) == 25 else 3
        out_planes = []
        for c in range(3):
            plane = [p[c] for p in stage]
            out_planes.append([fn(_window(plane, w, h, x, y, size))
                               for y in range(h) for x in range(w)])
        out = list(zip(*out_planes))
    return [_point(px, cfg, cfg["post_grey"], cfg["post_thresh"]) for px in out]


GAUSS_5X5 = (1, 4, 6, 4, 1, 4, 16, 24, 16, 4, 6, 24, 36, 24, 6, 4, 16, 24, 16, 4, 1, 4, 6, 4, 1)
SIGNED_5X5 = (-3, 0, 2, -1, 1, 5, -2, 0, 7, -4, 0, 3, 9, -128, 127, 1, -6, 4, 0, -1, 2, 0, -5, 8, -2)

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
    ("conv box + post grey", {"spatial": 2, "kernel": (1,) * 9, "shift": 3, "post_grey": True}),
    ("conv laplacian + post threshold", {"spatial": 2, "kernel": (0, -1, 0, -1, 4, -1, 0, -1, 0),
                                         "post_thresh": True}),
    ("full chain conv", {"pre_grey": True, "spatial": 2, "kernel": (1, 2, 1, 2, 4, 2, 1, 2, 1),
                         "shift": 4, "post_grey": True, "post_thresh": True}),
    # 5x5 kernels need a HIP build with KERNEL_SIZE 5
    ("conv 5x5 gaussian", {"spatial": 2, "kernel": GAUSS_5X5, "shift": 8}),
    ("conv 5x5 signed + post threshold", {"spatial": 2, "kernel": SIGNED_5X5, "shift": 2,
                                          "post_thresh": True}),
    ("conv 5x5 box + pre grey", {"pre_grey": True, "spatial": 2, "kernel": (1,) * 25, "shift": 5}),
]


def make_image(w, h, seed):
    rng = random.Random(seed)
    return [(rng.randrange(256), rng.randrange(256), rng.randrange(256)) for _ in range(w * h)]


def golden_case(ser, name, w, h, pixels, cfg, opts):
    """Configure, send a frame, process it, and compare every read-back pixel to the model."""
    ok = configure(ser, name, w, h, cfg)
    ok &= send_frame_data(ser, f"{name}: data", pixels, opts)
    ok &= expect_response(ser, f"{name}: frame process", [0x15], [0x15, 0x00], timeout=3.0)
    ok &= read_frame_pixels(ser, f"{name}: read", golden_frame(pixels, w, h, cfg), opts)
    return bool(ok)


# Distinct taps: any axis flip, transpose, or 180 rotation changes the output.
ORIENTATION_KERNEL = (1, 2, 3, 4, 5, 6, 7, 8, 9)


def selected(name, opts):
    """True if no --only filter is given, or name contains one of the filter strings."""
    return not opts.only or any(s in name for s in opts.only)


def orientation_test(ser, opts):
    """Single bright corner pixel on a 3x3 frame: output reveals the kernel orientation."""
    pixels = [(0, 0, 0)] * 9
    pixels[0] = (10, 10, 10)
    cfg = dict(DEFAULT_CFG, spatial=2, kernel=ORIENTATION_KERNEL, shift=0)
    return golden_case(ser, "conv orientation 3x3", 3, 3, pixels, cfg, opts)


def orientation_test_5x5(ser, opts):
    """Single bright corner pixel on a 5x5 frame with taps 1..25: reveals the 5x5 kernel orientation."""
    pixels = [(0, 0, 0)] * 25
    pixels[0] = (5, 5, 5)
    cfg = dict(DEFAULT_CFG, spatial=2, kernel=tuple(range(1, 26)), shift=0)
    return golden_case(ser, "conv orientation 5x5", 5, 5, pixels, cfg, opts)


def golden_tests(ser, opts):
    results = []
    for w, h in [(7, 5), (2, 1)]:
        pixels = make_image(w, h, seed=w * 10 + h)
        for name, overrides in GOLDEN_CASES:
            if selected(name, opts):
                cfg = dict(DEFAULT_CFG, **overrides)
                results.append(golden_case(ser, f"{name} {w}x{h}", w, h, pixels, cfg, opts))
    return results


def benchmark(ser, w, h, cfg, opts):
    """Time transmit (DATA with acks), processing (FRAME_PROCESS) and receive (FRAME_READ) for one frame."""
    pixels = make_image(w, h, opts.seed)
    data_frames = data_wire_frames(pixels)
    read_frames = read_wire_frames(w * h)
    nbytes = 3 * w * h
    print(f"\nbench {w}x{h} ({nbytes} bytes each way), window {opts.window}, "
          f"pipeline 0x{cfg['pipe']:02X}, repeat {opts.repeat}")

    all_ok = True
    runs = []
    for run in range(1, opts.repeat + 1):
        configured = configure(ser, f"bench run {run}", w, h, cfg)

        ser.reset_input_buffer()
        t0 = time.perf_counter()
        acks = pipeline_requests(ser, data_frames, opts)
        t1 = time.perf_counter()
        processed = expect_response(ser, f"bench run {run}: frame process", [0x15], [0x15, 0x00], timeout=3.0)
        t2 = time.perf_counter()
        reads = pipeline_requests(ser, read_frames, opts)
        t3 = time.perf_counter()

        errors = sum(1 for r in acks if r != DATA_ACK)
        for i, r in enumerate(reads):
            count = min(READ_MAX_PIXELS, w * h - i * READ_MAX_PIXELS)
            if r is None or r[0] != DATA or len(r[1]) != 3 * count:
                errors += 1

        tx, proc, rx = t1 - t0, t2 - t1, t3 - t2
        runs.append((tx, proc, rx))
        all_ok &= configured and processed and errors == 0
        print(f"run {run}: tx {tx:.3f} s ({nbytes / tx / 1000:.1f} KB/s) | process {proc:.3f} s | "
              f"rx {rx:.3f} s ({nbytes / rx / 1000:.1f} KB/s) | errors {errors}")

    if len(runs) > 1:
        tx, proc, rx = (sum(col) / len(runs) for col in zip(*runs))
        print(f"mean: tx {tx:.3f} s | process {proc:.3f} s | rx {rx:.3f} s | total {tx + proc + rx:.3f} s")
    print(f"\n{'PASS' if all_ok else 'FAIL'}: bench")
    return bool(all_ok)


def parse_res(text):
    m = re.fullmatch(r"(\d+)[xX](\d+)", text)
    if not m:
        raise argparse.ArgumentTypeError("expected WxH, for example 640x480")
    w, h = int(m[1]), int(m[2])
    if not (1 <= w <= 640 and 1 <= h <= 480):
        raise argparse.ArgumentTypeError("W must be 1..640 and H must be 1..480")
    return w, h


def parse_rgb(text):
    parts = [int(p) for p in text.split(",")]
    if len(parts) != 3 or not all(0 <= p <= 255 for p in parts):
        raise argparse.ArgumentTypeError("expected R,G,B with each value 0..255")
    return tuple(parts)


def parse_args(argv=None):
    p = argparse.ArgumentParser(description="ECE 544 UART protocol test for hip_app")
    p.add_argument("--port", default=PORT, help="serial port (default: %(default)s)")
    p.add_argument("--baud", type=int, default=BAUD, help="must match C_BAUDRATE in scripts/gen_bd.tcl (default: %(default)s)")
    p.add_argument("--timeout", type=float, default=2.0, help="reply timeout in seconds (default: %(default)s)")
    p.add_argument("--window", type=int, default=4,
                   help="max unanswered DATA/FRAME_READ frames; 1 = stop-and-wait; "
                        "keep <= queue depths in hip_app.h (default: %(default)s)")
    p.add_argument("--mode", choices=["test", "bench"], default="test",
                   help="test: golden suite; bench: timed transfer of one frame (default: %(default)s)")
    p.add_argument("--only", action="append", default=[], metavar="SUBSTR",
                   help="test mode: run only golden cases whose name contains SUBSTR (repeatable)")
    p.add_argument("--res", type=parse_res, default=(640, 480), metavar="WxH",
                   help="bench frame size, 1..640 x 1..480 (default: 640x480)")
    p.add_argument("--repeat", type=int, default=1, help="bench repetitions (default: %(default)s)")
    p.add_argument("--seed", type=int, default=1, help="bench image random seed (default: %(default)s)")
    p.add_argument("--pipeline", type=lambda s: int(s, 0), default=0x00,
                   help="bench SET_PIPELINE byte, e.g. 0x01 for greyscale (default: 0x00)")
    p.add_argument("--rgb", type=parse_rgb, default=DEFAULT_CFG["rgb"], metavar="R,G,B",
                   help="bench greyscale weights (default: 77,150,29)")
    p.add_argument("--threshold", type=int, default=128, help="bench threshold 0..255 (default: %(default)s)")
    p.add_argument("--kernel", type=int, nargs=9, default=IDENTITY, metavar="K",
                   help="bench 3x3 kernel, nine values row-major (default: identity)")
    p.add_argument("--shift", type=int, default=0, help="bench kernel shift 0..7 (default: %(default)s)")
    opts = p.parse_args(argv)
    if opts.window < 1 or opts.repeat < 1 or opts.timeout <= 0:
        p.error("--window and --repeat must be >= 1, --timeout must be > 0")
    if not 0 <= opts.threshold <= 255:
        p.error("--threshold must be 0..255")
    return opts


def main(argv=None):
    opts = parse_args(argv)
    with serial.Serial(opts.port, opts.baud, bytesize=serial.EIGHTBITS,
                       parity=serial.PARITY_NONE, stopbits=serial.STOPBITS_ONE, timeout=0.2) as ser:
        time.sleep(0.5)
        results = [expect_response(ser, "ping", [0x01], [0x01, 0x00], opts.timeout)]
        if not results[0]:
            print("\nNo PING reply, aborting.")
            return
        if opts.mode == "bench":
            cfg = dict(DEFAULT_CFG, rgb=opts.rgb, threshold=opts.threshold,
                       kernel=opts.kernel, shift=opts.shift, pipe=opts.pipeline)
            benchmark(ser, *opts.res, cfg, opts)
            return
        results += [
            expect_response(ser, "set threshold 0x80",    [0x10, 0x80],             [0x10, 0x00]),
            expect_response(ser, "set RGB 10,20,30",      [0x11, 0x10, 0x20, 0x30], [0x11, 0x00]),
            expect_response(ser, "set pipeline greyscale", [0x18, 0x01],           [0x18, 0x00]),
            expect_response(ser, "pipeline spatial 3 (bad)", [0x18, 0x0C],         [0x18, 0x03]),
            expect_response(ser, "pipeline conv + post grey/threshold", [0x18, 0x38], [0x18, 0x00]),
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
            expect_response(ser, "set kernel (box, shift 0)", [0x17, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0x00, 0x00], [0x17, 0x00]),
            expect_response(ser, "set kernel 5x5 (box, shift 0)", [0x17, *[1] * 25, 0x00, 0x00], [0x17, 0x00]),
            expect_response(ser, "set kernel 4x4 (bad length)", [0x17, *[1] * 16, 0x00, 0x00], [0x17, 0x01]),
            bad_checksum_test(ser),
        ]
        results += golden_tests(ser, opts)
        if selected("conv orientation", opts):
            results.append(orientation_test(ser, opts))
            results.append(orientation_test_5x5(ser, opts))
    print(f"\n{sum(results)}/{len(results)} tests passed")


if __name__ == "__main__":
    main()
