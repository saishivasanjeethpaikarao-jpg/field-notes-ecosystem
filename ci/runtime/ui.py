#!/usr/bin/env python3
"""Tiny uiautomator helper. Reads the live UI tree from the emulator.

  ui.py dump OUT.xml        save a hierarchy dump
  ui.py find TEXT           print "x y" of first node whose text or content-desc contains TEXT
  ui.py findx TEXT          same but exact (case-insensitive) match
  ui.py findid RESID        same, matching resource-id suffix
  ui.py has TEXT            exit 0 when present
  ui.py texts               print all visible text / content-desc values
Exit code 1 when nothing matches.
"""
import re
import subprocess
import sys
import xml.etree.ElementTree as ET

REMOTE = '/sdcard/fn_ui.xml'


def dump(path='/tmp/fn_ui.xml'):
    for _ in range(3):
        subprocess.run(['adb', 'shell', 'uiautomator', 'dump', REMOTE],
                       capture_output=True, text=True, timeout=60)
        r = subprocess.run(['adb', 'pull', REMOTE, path], capture_output=True, text=True, timeout=60)
        if r.returncode == 0:
            try:
                ET.parse(path)
                return path
            except ET.ParseError:
                pass
    return None


def nodes(path):
    for n in ET.parse(path).iter('node'):
        yield n


def center(n):
    m = re.match(r'\[(\d+),(\d+)\]\[(\d+),(\d+)\]', n.get('bounds', ''))
    if not m:
        return None
    x1, y1, x2, y2 = map(int, m.groups())
    return (x1 + x2) // 2, (y1 + y2) // 2


def main():
    cmd = sys.argv[1]
    arg = sys.argv[2] if len(sys.argv) > 2 else ''
    out = arg if cmd == 'dump' and arg else '/tmp/fn_ui.xml'
    p = dump(out)
    if not p:
        print('no-dump', file=sys.stderr)
        sys.exit(2)
    if cmd == 'dump':
        return
    if cmd == 'texts':
        for n in nodes(p):
            for k in ('text', 'content-desc'):
                if n.get(k):
                    print(n.get(k).replace('\n', ' '))
        return
    key = arg.lower()
    for n in nodes(p):
        if cmd == 'findid':
            hit = n.get('resource-id', '').endswith(arg)
        elif cmd == 'findx':
            hit = key in (n.get('text', '').lower(), n.get('content-desc', '').lower())
        else:
            hit = key in (n.get('text', '') + '\n' + n.get('content-desc', '')).lower()
        if hit:
            c = center(n)
            if c and cmd in ('find', 'findid', 'findx'):
                print(c[0], c[1])
            sys.exit(0)
    sys.exit(1)


main()
