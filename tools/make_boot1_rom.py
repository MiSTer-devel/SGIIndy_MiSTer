#!/usr/bin/env python3
"""Make boot1.rom: an Ethernet (MAC) address for the SGI Indy core.

You only need this to run SGI Indy cores on more than one MiSTer on the same
network at the same time. Without boot1.rom every core uses the built-in
address 08:00:69:12:34:56, which is fine for one machine but makes two of
them clash.

The script picks a random address under SGI's prefix (08:00:69:xx:xx:xx),
prints it and writes it to boot1.rom as six bytes, most significant first.
The MiSTer uploads games/SGIIndy/boot1.rom to the core at every start, and
the PROM and IRIX see it as the machine's address (`printenv eaddr` in the
PROM's command monitor).

    python3 make_boot1_rom.py                 # on the MiSTer: writes
                                              #   /media/fat/games/SGIIndy/boot1.rom
    python3 make_boot1_rom.py boot1.rom       # anywhere: writes that file
    python3 make_boot1_rom.py --show [FILE]   # print the address in a file
    python3 make_boot1_rom.py --force         # replace an existing file

Run it once for each MiSTer, and keep the file: if the address changes, IRIX
and the other machines on the network see a new machine. Python 3 only, no
extra packages; the MiSTer's own python3 runs it.
"""
import argparse
import os
import secrets
import sys

OUI = (0x08, 0x00, 0x69)                       # Silicon Graphics
DEFAULT = bytes((0x08, 0x00, 0x69, 0x12, 0x34, 0x56))   # the core's built-in one
MISTER_PATH = "/media/fat/games/SGIIndy/boot1.rom"


def fmt(mac):
    return ":".join("%02x" % b for b in mac)


def random_mac():
    while True:
        mac = bytes(OUI) + secrets.token_bytes(3)
        # Not the core's default (that is what every board without a file
        # uses), and not all-zeros/all-ones in the device part.
        if mac != DEFAULT and mac[3:] not in (b"\0\0\0", b"\xff\xff\xff"):
            return mac


def default_path():
    if os.path.isdir(os.path.dirname(MISTER_PATH)):
        return MISTER_PATH
    return "boot1.rom"


def read_mac(path):
    with open(path, "rb") as fh:
        data = fh.read()
    if len(data) != 6:
        sys.exit("%s is %d bytes, not 6: not a boot1.rom" % (path, len(data)))
    return data


def main():
    ap = argparse.ArgumentParser(
        description="Write boot1.rom with a random SGI Ethernet address.")
    ap.add_argument("file", nargs="?",
                    help="where to write (default: %s on a MiSTer, "
                         "else ./boot1.rom)" % MISTER_PATH)
    ap.add_argument("--force", action="store_true",
                    help="replace a boot1.rom that already exists")
    ap.add_argument("--show", action="store_true",
                    help="only print the address already in the file")
    args = ap.parse_args()
    path = args.file or default_path()

    if args.show:
        print("%s: %s" % (path, fmt(read_mac(path))))
        return

    if os.path.exists(path) and not args.force:
        old = read_mac(path)
        sys.exit("%s already holds %s - keeping it.\n"
                 "Use --force to replace it with a new random address."
                 % (path, fmt(old)))

    mac = random_mac()
    with open(path, "wb") as fh:
        fh.write(mac)
    print()
    print("    Ethernet address:  %s" % fmt(mac))
    print()
    print("Written to %s" % os.path.abspath(path))
    if path != MISTER_PATH:
        print("Copy it to %s on the MiSTer." % MISTER_PATH)
    print("It takes effect the next time the core is loaded.")


if __name__ == "__main__":
    main()
