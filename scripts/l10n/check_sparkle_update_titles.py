#!/usr/bin/env python3
"""Verify the final framework still references each distinct update title (#6184)."""
import re
import subprocess
import sys


TITLES = (
    "You’re up to date!",
    "%1$@ can’t be updated if it’s running from the location it was downloaded to.",
    "%1$@ can’t be updated because it was opened from a read-only or a temporary location.",
)


def check_titles(binary, arch):
    dump = subprocess.check_output([
        'xcrun', 'dyld_info', '-arch', arch, '-fixups', '-section', '__TEXT', '__ustring', binary,
    ], text=True)
    rows = re.findall(r'^0x([\dA-Fa-f]+): ([\da-fA-F ]+)$', dump, re.MULTILINE)
    if not rows:
        sys.exit(f'{arch}: no UTF-16 strings found in {binary}')
    start = int(rows[0][0], 16)
    data = bytes.fromhex(' '.join(row for _, row in rows))
    # The broken binary still contains the text. Only a check of the linked string objects
    # catches multiple titles pointing to the same warning.
    targets = re.findall(r'__cfstring\s+0x\w+\s+rebase\s+0x([\da-fA-F]+)', dump)
    offsets = [int(target, 16) - start for target in targets]
    for title in TITLES:
        encoded = (title + '\0').encode('utf-16-le')
        if not any(data.startswith(encoded, offset) for offset in offsets if 0 <= offset < len(data)):
            sys.exit(f'{arch}: missing linked Sparkle title {title!r}')


if __name__ == '__main__':
    for architecture in ('x86_64', 'arm64'):
        check_titles(sys.argv[1], architecture)
