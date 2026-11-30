#!/usr/bin/env python3
"""Host side of the UART -> DDR -> UART datapath test (see uart_to_ddr.c).

Sends a data pattern to the FPGA ('W' command), reads it back from DDR
('R' command) and compares.

Usage: python3 uart_wr_test.py /dev/ttyUSB1 [--bytes 1024] [--pattern random]
Requires: pip install pyserial
"""
import argparse
import os
import struct
import sys
import time

import serial

BAUD = 921600
MAX_BYTES = 4 * 1024 * 1024
CHUNK = 256


def make_pattern(kind: str, n: int) -> bytes:
    if kind == "random":
        return os.urandom(n)
    if kind == "ramp":
        return bytes(i & 0xFF for i in range(n))
    if kind == "gradient":
        return bytes(((i % 640) * 255 // 639) & 0xFF for i in range(n))
    return b"".join(struct.pack("<I", 0xA5000000 | i) for i in range(n // 4))


def hexdump(label: str, data: bytes, limit: int) -> None:
    shown = data[:limit]
    print(f"{label} (first {len(shown)} of {len(data)} bytes):")
    for off in range(0, len(shown), 16):
        row = shown[off:off + 16]
        hx = " ".join(f"{b:02X}" for b in row)
        asc = "".join(chr(b) if 32 <= b < 127 else "." for b in row)
        print(f"  {off:06X}  {hx:<47}  |{asc}|")


def read_exact(ser: serial.Serial, n: int) -> bytes:
    data = ser.read(n)
    if len(data) != n:
        raise TimeoutError(f"expected {n} bytes, got {len(data)}")
    return data


def write_ddr(ser: serial.Serial, data: bytes) -> None:
    ser.write(b"W" + struct.pack("<I", len(data)))
    for i in range(0, len(data), CHUNK):
        ser.write(data[i:i + CHUNK])
    ser.flush()
    resp = read_exact(ser, 1)
    if resp != b"K":
        raise RuntimeError(f"write failed: {resp!r} {ser.read(1)!r}")


def read_ddr(ser: serial.Serial, n: int) -> bytes:
    ser.write(b"R" + struct.pack("<I", n))
    ser.flush()
    return read_exact(ser, n)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("port", help="serial port, e.g. /dev/ttyUSB1 or COM5")
    ap.add_argument("--bytes", type=int, default=1024,
                    help="transfer size, multiple of 4 (default 1024)")
    ap.add_argument("--width", type=int, help="image width in pixels")
    ap.add_argument("--height", type=int, help="image height in pixels")
    ap.add_argument("--bpp", type=int, default=1,
                    help="bytes per pixel for --width/--height (default 1)")
    ap.add_argument("--image", action="store_true",
                    help="shortcut for a 640x480 8-bit image (307200 bytes)")
    ap.add_argument("--pattern",
                    choices=["random", "ramp", "words", "gradient"],
                    default="random")
    ap.add_argument("--timeout", type=float, default=5.0)
    ap.add_argument("--dump", type=int, default=64,
                    help="bytes of each buffer to hexdump / words*4 to list "
                         "in the comparison table (default 64)")
    args = ap.parse_args()

    if args.image:
        args.width, args.height = 640, 480
    if args.width and args.height:
        args.bytes = args.width * args.height * args.bpp
        print(f"Image {args.width}x{args.height}x{args.bpp}B = {args.bytes} bytes")

    if args.bytes <= 0 or args.bytes % 4 or args.bytes > MAX_BYTES:
        ap.error(f"--bytes must be a multiple of 4 in 4..{MAX_BYTES}")

    with serial.Serial(args.port, BAUD, bytesize=serial.EIGHTBITS,
                       parity=serial.PARITY_NONE, stopbits=serial.STOPBITS_ONE,
                       timeout=args.timeout) as ser:
        ser.reset_input_buffer()  # drop the boot banner
        tx = make_pattern(args.pattern, args.bytes)
        # Each byte takes ~10 bit-times on the wire; extend the per-call timeout
        ser.timeout = args.timeout + len(tx) * 10 / BAUD

        print(f"Port {ser.port} @ {BAUD} 8N1, pattern '{args.pattern}', "
              f"{len(tx)} bytes ({len(tx) // 4} words)")
        hexdump("TX data", tx, args.dump)

        print(f"\n[1/2] WRITE: cmd 'W' len={len(tx)} -> UART -> AXIS -> DMA S2MM -> DDR")
        t0 = time.perf_counter()
        write_ddr(ser, tx)
        dt = time.perf_counter() - t0
        print(f"      ACK 'K' received in {dt * 1000:.1f} ms "
              f"({len(tx) / dt / 1024:.1f} KiB/s)")

        print(f"\n[2/2] READ:  cmd 'R' len={len(tx)} -> DDR -> DMA MM2S -> AXIS -> UART")
        t0 = time.perf_counter()
        rx = read_ddr(ser, len(tx))
        dt = time.perf_counter() - t0
        print(f"      {len(rx)} bytes received in {dt * 1000:.1f} ms "
              f"({len(rx) / dt / 1024:.1f} KiB/s)")
        hexdump("RX data", rx, args.dump)

    print("\nWord comparison (little-endian):")
    print(" Idx |    Sent    |  Received  | Status")
    word_errors = 0
    shown = 0
    for w in range(len(tx) // 4):
        s = struct.unpack_from("<I", tx, 4 * w)[0]
        r = struct.unpack_from("<I", rx, 4 * w)[0]
        bad = s != r
        word_errors += bad
        if shown < args.dump // 4 or bad and shown < args.dump // 4 + 16:
            print(f" {w:3d} | 0x{s:08X} | 0x{r:08X} | {'FAIL <--' if bad else 'PASS'}")
            shown += 1
    if shown < len(tx) // 4:
        print(f" ... ({len(tx) // 4 - shown} more words not shown)")

    errors = [i for i in range(len(tx)) if tx[i] != rx[i]]
    print()
    if not errors:
        print(f"PASS: {len(tx)} bytes matched")
        return 0

    print(f"FAIL: {len(errors)} / {len(tx)} bytes mismatched "
          f"({word_errors} words), first at offset {errors[0]}")
    for i in errors[:16]:
        print(f"  [{i:6d}] sent 0x{tx[i]:02X} got 0x{rx[i]:02X}")
    return 1


if __name__ == "__main__":
    sys.exit(main())
