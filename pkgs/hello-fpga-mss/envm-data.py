#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Mika Tammi
# SPDX-License-Identifier: MIT
"""Write the content of hello-fpga-mss's eNVM client as Intel HEX.

The client holds WORDS words of 32 bits, little-endian, from address 0 of
the file (Libero puts the client at its base address in the eNVM): WORDS - 1
pseudo-random words from SEED, then their hash, which the design checks.
Starting from 0, the hash is rotated left by one bit and exclusive-ored
with each word in turn.
"""

import argparse
import random
import struct
import sys

MASK = 0xFFFFFFFF


def content(words, seed):
    rng = random.Random(seed)
    data = [rng.getrandbits(32) for _ in range(words - 1)]
    digest = 0
    for word in data:
        digest = (((digest << 1) | (digest >> 31)) & MASK) ^ word
    return data + [digest]


def record(address, kind, payload):
    fields = bytes([len(payload), address >> 8, address & 0xFF, kind]) + payload
    return ":%s%02X" % (fields.hex().upper(), -sum(fields) & 0xFF)


def intel_hex(data):
    if len(data) > 0x10000:
        sys.exit("envm-data.py: more than 64 KB needs extended addresses")
    lines = [
        record(offset, 0, data[offset : offset + 16])
        for offset in range(0, len(data), 16)
    ]
    return "\n".join(lines + [record(0, 1, b"")]) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--words", type=int, required=True)
    parser.add_argument("--seed", type=int, required=True)
    args = parser.parse_args()
    if args.words < 2:
        parser.error("--words must be at least 2")
    data = b"".join(struct.pack("<I", word) for word in content(args.words, args.seed))
    sys.stdout.write(intel_hex(data))


if __name__ == "__main__":
    main()
