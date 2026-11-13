#!/usr/bin/env python3
"""Writes clearly synthetic test data: a 2 s 440 Hz tone WAV and a notes.json.

usage: seed.py OUTDIR APP_DOCS_DIR
Nothing here is a real recording or a real visit.
"""
import datetime
import json
import math
import struct
import sys
import wave

out, docs = sys.argv[1], sys.argv[2]
with wave.open(out + '/synthetic_seed.wav', 'wb') as w:
    w.setnchannels(1)
    w.setsampwidth(2)
    w.setframerate(16000)
    w.writeframes(b''.join(
        struct.pack('<h', int(8000 * math.sin(2 * math.pi * 440 * i / 16000)))
        for i in range(32000)))
now = datetime.datetime.now()
notes = [
    {
        'id': 'synthetic-1',
        'createdAt': (now - datetime.timedelta(hours=2)).isoformat(),
        'type': 'Field Visit',
        'audioPath': docs + '/synthetic_seed.wav',
        'durationSec': 2,
        'transcript': 'SYNTHETIC TEST NOTE alpha. Not a real visit.',
        'originalTranscript': 'SYNTHETIC TEST NOTE alpha. Not a real visit.',
        'details': '',
        'summary': 'Synthetic summary for emulator test.',
        'speakersSeparated': None,
        'transcriptionEngine': 'synthetic',
        'reviewed': True,
        'recovered': False,
    },
    {
        'id': 'synthetic-2',
        'createdAt': (now - datetime.timedelta(hours=30)).isoformat(),
        'type': 'Field Visit',
        'audioPath': '',
        'durationSec': 0,
        'transcript': 'SYNTHETIC REMINDER NOTE beta. Not a real visit.',
        'originalTranscript': 'SYNTHETIC REMINDER NOTE beta. Not a real visit.',
        'details': '',
        'summary': '',
        'speakersSeparated': None,
        'transcriptionEngine': 'synthetic',
        'reviewed': True,
        'recovered': False,
        'reminderAt': (now - datetime.timedelta(hours=1)).isoformat(),
    },
]
json.dump(notes, open(out + '/notes.json', 'w'))
