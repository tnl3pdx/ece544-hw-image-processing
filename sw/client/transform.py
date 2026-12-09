#!/usr/bin/env python3
"""transform.py: Image transformations on an FPGA

Usage:
  transform.py sobel <image> [options]
  transform.py convolve <image> <kernel> [options]
  transform.py <image> [options]
  transform.py (-h | --help)
  transform.py --version

Options:
  -h --help            Show this screen.
  --version            Show version.
  --port=<PATH>        Default TTY to use. [default: /dev/ttyUSB1]
  -o --output=<PATH>   Path to output image.
  --pre-thresh=<NUM>   Add pre-thresholding.
  --post-thresh=<NUM>  Add post-thresholding.
  --pre-grey           Add pre-greyscaling.
  --post-grey          Add post-greyscaling.
  --scale=<N>          Convolution KERNEL_SCALE, a signed 16-bit value.
  --weights=<W>        Greyscale weights, a preset or R,G,B. [default: bt601]

<kernel> is either a preset name, or 9 (3x3) or 25 (5x5) integers from
-128 to 127 in row-major order, separated by commas, for example
0,-1,0,-1,4,-1,0,-1,0. 5x5 kernels need the KERNEL_SIZE 5 hardware build.

3x3 kernel presets (rows separated by /, default scale in brackets):
  identity   0  0  0 /  0  1  0 /  0  0  0   [0]
  box        1  1  1 /  1  1  1 /  1  1  1   [8, divides by 8]
  gaussian   1  2  1 /  2  4  2 /  1  2  1   [15, divides by 16]
  sharpen    0 -1  0 / -1  5 -1 /  0 -1  0   [0]
  edge      -1 -1 -1 / -1  8 -1 / -1 -1 -1   [0]
  laplacian  0 -1  0 / -1  4 -1 /  0 -1  0   [0]
  emboss    -2 -1  0 / -1  1  1 /  0  1  2   [0]

5x5 kernel presets (default scale in brackets):
  gaussian5  binomial blur, 1 4 6 4 1 by 1 4 6 4 1       [255, divides by 256]
  motion5    horizontal motion blur, middle row 1 2 2 2 1 [7, divides by 8]
  sharpen5   original plus a quarter of log5             [3, divides by 4]
  log5       Laplacian of Gaussian (Mexican hat) edges   [0]
  emboss5    wide emboss, -1 above-left to 1 below-right [0]

The scale applies only to convolve and is sent to the board as is. A
value s >= 0 divides the result by s + 1, rounded down to a power of 2.
It defaults to the preset's scale, or 0 for a kernel given as numbers.
Negative results clamp to 0, so the edge kernels show edges on one side.

Greyscale computes (R*wr + G*wg + B*wb) / 256 and clamps it to 255, so
weights that add up to 256 keep the brightness. --weights takes three
integers from 0 to 255 separated by commas, for example 85,86,85, or one
of these presets:
  bt601     77 150  29   (ITU-R BT.601, the board's default)
  bt709     54 183  19   (ITU-R BT.709, HDTV)
  average   85  86  85   (equal parts)
  red      255   0   0   (red channel only)
  green      0 255   0   (green channel only)
  blue       0   0 255   (blue channel only)

The output defaults to <image name>_out.png next to the input image.
"""
import sys
import time
from pathlib import Path

import serial
from docopt import docopt
from PIL import Image

VERSION = "transform.py 1.0"

BAUD = 921600       # must match C_BAUDRATE in scripts/gen_bd.tcl
TIMEOUT = 2.0       # seconds to wait for each reply
PROCESS_TIMEOUT = 5.0
WINDOW = 4          # max unanswered DATA/FRAME_READ frames; keep <= queue depths in hip_app.h

MAX_W, MAX_H = 640, 480

SYNC = 0xA5
CMD, DATA, RESP = 0x01, 0x02, 0x03

DATA_MAX_PIXELS = 85
READ_MAX_PIXELS = 63
DATA_ACK = (RESP, bytes([0x20, 0x00]))

IDENTITY = (0, 0, 0, 0, 1, 0, 0, 0, 0)

# name: (kernel, default KERNEL_SCALE); keep in step with the table in the docstring.
KERNEL_PRESETS = {
    "identity":  (IDENTITY, 0),
    "box":       ((1, 1, 1, 1, 1, 1, 1, 1, 1), 8),
    "gaussian":  ((1, 2, 1, 2, 4, 2, 1, 2, 1), 15),
    "sharpen":   ((0, -1, 0, -1, 5, -1, 0, -1, 0), 0),
    "edge":      ((-1, -1, -1, -1, 8, -1, -1, -1, -1), 0),
    "laplacian": ((0, -1, 0, -1, 4, -1, 0, -1, 0), 0),
    "emboss":    ((-2, -1, 0, -1, 1, 1, 0, 1, 2), 0),
    "gaussian5": ((1, 4, 6, 4, 1,
                   4, 16, 24, 16, 4,
                   6, 24, 36, 24, 6,
                   4, 16, 24, 16, 4,
                   1, 4, 6, 4, 1), 255),
    "motion5":   ((0, 0, 0, 0, 0,
                   0, 0, 0, 0, 0,
                   1, 2, 2, 2, 1,
                   0, 0, 0, 0, 0,
                   0, 0, 0, 0, 0), 7),
    "sharpen5":  ((0, 0, -1, 0, 0,
                   0, -1, -2, -1, 0,
                   -1, -2, 20, -2, -1,
                   0, -1, -2, -1, 0,
                   0, 0, -1, 0, 0), 3),
    "log5":      ((0, 0, -1, 0, 0,
                   0, -1, -2, -1, 0,
                   -1, -2, 16, -2, -1,
                   0, -1, -2, -1, 0,
                   0, 0, -1, 0, 0), 0),
    "emboss5":   ((-1, -1, -1, -1, 0,
                   -1, -1, -1, 0, 1,
                   -1, -1, 1, 1, 1,
                   -1, 0, 1, 1, 1,
                   0, 1, 1, 1, 1), 0),
}

# name: (R, G, B) greyscale weights; keep in step with the table in the docstring.
GREY_WEIGHT_PRESETS = {
    "bt601":   (77, 150, 29),
    "bt709":   (54, 183, 19),
    "average": (85, 86, 85),
    "red":     (255, 0, 0),
    "green":   (0, 255, 0),
    "blue":    (0, 0, 255),
}

# Defaults match the firmware boot settings.
DEFAULT_CFG = {
    "rgb": GREY_WEIGHT_PRESETS["bt601"],
    "threshold": 128,
    "pre_grey": False,
    "pre_thresh": False,
    "spatial": 0,            # 0 none, 1 Sobel, 2 convolution
    "post_grey": False,
    "post_thresh": False,
    "kernel": IDENTITY,
    "scale": 0,
}

STATUS_NAMES = {0x00: "OK", 0x01: "bad length", 0x02: "unknown opcode",
                0x03: "bad argument", 0x05: "bad state"}


class HipError(Exception):
    """The board did not reply, or replied with an error."""


# --- framing ---------------------------------------------------------------

def build_frame(ftype, payload):
    """Encode one frame: SYNC | TYPE | LEN_LO | LEN_HI | PAYLOAD | XOR checksum."""
    payload = bytes(b & 0xFF for b in payload)  # signed kernel coefficients as two's complement
    n = len(payload)
    chk = ftype ^ (n & 0xFF) ^ (n >> 8)
    for b in payload:
        chk ^= b
    return bytes([SYNC, ftype, n & 0xFF, n >> 8]) + payload + bytes([chk])


def read_frame(ser, timeout=TIMEOUT):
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
    ftype, len_lo, len_hi = hdr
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


def command(ser, name, payload, timeout=TIMEOUT):
    """Send one COMMAND frame and raise HipError unless the reply is [opcode][OK]."""
    ser.reset_input_buffer()
    ser.write(build_frame(CMD, payload))
    resp = read_frame(ser, timeout)
    if resp is None:
        raise HipError(f"{name}: no reply")
    if resp[0] != RESP or len(resp[1]) != 2 or resp[1][0] != payload[0]:
        raise HipError(f"{name}: unexpected reply {resp}")
    status = resp[1][1]
    if status != 0x00:
        raise HipError(f"{name}: status 0x{status:02X} ({STATUS_NAMES.get(status, 'error')})")


def pipeline_requests(ser, wire_frames, on_reply=None):
    """Send frames with at most WINDOW unanswered; return one reply (or None) per frame, in order."""
    replies = []
    sent = 0
    while len(replies) < len(wire_frames):
        while sent < len(wire_frames) and sent - len(replies) < WINDOW:
            ser.write(wire_frames[sent])
            sent += 1
        reply = read_frame(ser)
        if on_reply is not None:
            on_reply(len(replies), reply)
        replies.append(reply)
    return replies


# --- image transfer --------------------------------------------------------

def pipeline_byte(cfg):
    """Encode the pipeline in the HIP OPS layout used by SET_PIPELINE."""
    return ((0x01 if cfg["pre_grey"] else 0) |
            (0x02 if cfg["pre_thresh"] else 0) |
            (cfg["spatial"] << 2) |
            (0x10 if cfg["post_grey"] else 0) |
            (0x20 if cfg["post_thresh"] else 0))


def configure(ser, w, h, cfg):
    """Send SET_RGB, SET_THRESHOLD, SET_KERNEL, SET_PIPELINE, SET_SIZE and FRAME_BEGIN."""
    command(ser, "set rgb", [0x11, *cfg["rgb"]])
    command(ser, "set threshold", [0x10, cfg["threshold"]])
    try:
        command(ser, "set kernel", [0x17, *cfg["kernel"], *cfg["scale"].to_bytes(2, "little", signed=True)])
    except HipError as e:
        if len(cfg["kernel"]) == 25 and "status" in str(e):
            raise HipError(f"{e}; 5x5 kernels need the KERNEL_SIZE 5 bitstream and matching firmware") from e
        raise
    command(ser, "set pipeline", [0x18, pipeline_byte(cfg)])
    command(ser, "set size", [0x13, w & 0xFF, w >> 8, h & 0xFF, h >> 8])
    command(ser, "frame begin", [0x14])


def upload(ser, raw, progress=None):
    """Send packed RGB bytes as pipelined DATA frames; every frame must be acked OK."""
    step = 3 * DATA_MAX_PIXELS
    frames = [build_frame(DATA, raw[s:s + step]) for s in range(0, len(raw), step)]
    ser.reset_input_buffer()
    total = len(raw) // 3

    def on_reply(i, reply):
        if reply != DATA_ACK:
            raise HipError(f"upload: frame {i} not acked: got {reply}")
        if progress is not None:
            progress("send", min((i + 1) * DATA_MAX_PIXELS, total), total)

    pipeline_requests(ser, frames, on_reply)


def download(ser, total, progress=None):
    """Read total processed pixels back with pipelined FRAME_READ; return packed RGB bytes."""
    frames, counts = [], []
    for start in range(0, total, READ_MAX_PIXELS):
        count = min(READ_MAX_PIXELS, total - start)
        frames.append(build_frame(CMD, [0x16, start & 0xFF, (start >> 8) & 0xFF,
                                        (start >> 16) & 0xFF, count]))
        counts.append(count)
    ser.reset_input_buffer()
    out = bytearray()

    def on_reply(i, reply):
        count = counts[i]
        if reply is None or reply[0] != DATA or len(reply[1]) != 3 * count:
            raise HipError(f"download: bad reply at pixel {i * READ_MAX_PIXELS}: got {reply}")
        out.extend(reply[1])
        if progress is not None:
            progress("receive", len(out) // 3, total)

    pipeline_requests(ser, frames, on_reply)
    return bytes(out)


def transform(ser, img, cfg, progress=None):
    """Run one RGB image through the board; return (processed image, (upload, process, download) seconds)."""
    w, h = img.size
    configure(ser, w, h, cfg)

    t0 = time.perf_counter()
    upload(ser, img.tobytes(), progress)
    t1 = time.perf_counter()
    command(ser, "frame process", [0x15], timeout=PROCESS_TIMEOUT)
    t2 = time.perf_counter()
    raw = download(ser, w * h, progress)
    t3 = time.perf_counter()

    return Image.frombytes("RGB", (w, h), raw), (t1 - t0, t2 - t1, t3 - t2)


def periodic_progress(report, interval=1.0):
    """Limit progress messages while always reporting phase completion."""
    last = {}

    def update(phase, completed, total):
        now = time.monotonic()
        if phase not in last or now - last[phase] >= interval or completed == total:
            report(phase, completed, total)
            last[phase] = now

    return update


def cli_progress(phase, completed, total):
    label = "Sending" if phase == "send" else "Receiving"
    filled = completed * 20 // total
    print(f"{label}: [{'#' * filled}{'-' * (20 - filled)}] "
          f"{100 * completed / total:.1f}% ({completed}/{total} pixels)", flush=True)


# --- command line ----------------------------------------------------------

def parse_byte(text, name):
    try:
        value = int(text, 0)
    except ValueError:
        sys.exit(f"{name} must be an integer, got {text!r}")
    if not 0 <= value <= 255:
        sys.exit(f"{name} must be 0..255, got {value}")
    return value


def parse_kernel(text):
    """Return (kernel, default scale) for a preset name or nine integers."""
    preset = KERNEL_PRESETS.get(text.lower())
    if preset:
        return preset
    parts = text.replace(",", " ").split()
    try:
        kernel = tuple(int(p, 0) for p in parts)
    except ValueError:
        sys.exit(f"<kernel> must be a preset ({', '.join(KERNEL_PRESETS)}) "
                 f"or 9 or 25 integers, got {text!r}")
    if len(kernel) not in (9, 25):
        sys.exit(f"<kernel> must have 9 (3x3) or 25 (5x5) values, got {len(kernel)}")
    if not all(-128 <= k <= 127 for k in kernel):
        sys.exit("<kernel> values must be -128..127")
    return kernel, 0


def parse_weights(text):
    """Return (R, G, B) greyscale weights for a preset name or three integers."""
    preset = GREY_WEIGHT_PRESETS.get(text.lower())
    if preset:
        return preset
    parts = text.replace(",", " ").split()
    try:
        weights = tuple(int(p, 0) for p in parts)
    except ValueError:
        sys.exit(f"--weights must be a preset ({', '.join(GREY_WEIGHT_PRESETS)}) "
                 f"or R,G,B, got {text!r}")
    if len(weights) != 3:
        sys.exit(f"--weights must have three values, got {len(weights)}")
    if not all(0 <= w <= 255 for w in weights):
        sys.exit("--weights values must be 0..255")
    return weights


def parse_scale(text):
    try:
        scale = int(text, 0)
    except ValueError:
        sys.exit(f"--scale must be an integer, got {text!r}")
    if not -32768 <= scale <= 32767:
        sys.exit(f"--scale must be a signed 16-bit value, -32768..32767, got {scale}")
    return scale


def build_cfg(args):
    """Turn the docopt arguments into a pipeline configuration."""
    cfg = dict(DEFAULT_CFG, pre_grey=args["--pre-grey"], post_grey=args["--post-grey"],
               rgb=parse_weights(args["--weights"]))

    if args["sobel"]:
        cfg["spatial"] = 1
    elif args["convolve"]:
        cfg["spatial"] = 2
        cfg["kernel"], cfg["scale"] = parse_kernel(args["<kernel>"])

    # An explicit --scale overrides the preset's scale.
    if args["--scale"] is not None:
        if cfg["spatial"] != 2:
            sys.exit("--scale only applies to convolve")
        cfg["scale"] = parse_scale(args["--scale"])

    # The board has one threshold register shared by the pre and post stages.
    pre, post = args["--pre-thresh"], args["--post-thresh"]
    if pre is not None:
        cfg["pre_thresh"] = True
        cfg["threshold"] = parse_byte(pre, "--pre-thresh")
    if post is not None:
        cfg["post_thresh"] = True
        cfg["threshold"] = parse_byte(post, "--post-thresh")
    if pre is not None and post is not None and parse_byte(pre, "--pre-thresh") != cfg["threshold"]:
        sys.exit("--pre-thresh and --post-thresh share one threshold register; use the same value")
    return cfg


def output_path(args):
    if args["--output"]:
        return Path(args["--output"])
    src = Path(args["<image>"])
    return src.with_name(f"{src.stem}_out.png")


def main(argv=None):
    args = docopt(__doc__, argv=argv, version=VERSION)
    cfg = build_cfg(args)
    out_path = output_path(args)

    try:
        img = Image.open(args["<image>"]).convert("RGB")
    except OSError as e:
        sys.exit(f"cannot open image: {e}")
    w, h = img.size
    if not (1 <= w <= MAX_W and 1 <= h <= MAX_H):
        sys.exit(f"image is {w}x{h}; the board takes at most {MAX_W}x{MAX_H}")

    print(f"{args['<image>']} ({w}x{h}), pipeline 0x{pipeline_byte(cfg):02X} -> {out_path}")
    try:
        with serial.Serial(args["--port"], BAUD, timeout=0.2) as ser:
            time.sleep(0.5)
            command(ser, "ping", [0x01])
            result, times = transform(ser, img, cfg, periodic_progress(cli_progress))
    except serial.SerialException as e:
        sys.exit(f"serial port: {e}")
    except HipError as e:
        sys.exit(f"board error: {e}")

    print("upload {:.2f} s | process {:.2f} s | download {:.2f} s".format(*times))
    result.save(out_path)
    print(f"saved {out_path}")


if __name__ == "__main__":
    main()
