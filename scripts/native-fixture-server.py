#!/usr/bin/env python3
"""Loopback-only native UI fixtures. Never load credentials or real account data."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs, urlencode, unquote
from threading import Condition, Lock
from collections import OrderedDict
import json
import argparse
import hashlib
import io
import math
import re
import struct
import time
import unicodedata
import wave
import zlib
from pathlib import Path

ALBUMS = [{"id": f"fixture-album-{n}", "name": f"Fixture album {n}", "artist": "ZayMusic", "artistId": "fixture-artist", "coverArt": f"al-fixture-{n}", "songCount": 2, "year": 2026, "releaseTypes": ["single" if n == 4 else "album"]} for n in range(1, 5)]
SONGS = [{"id": f"fixture-{i}", "title": f"Fixture song {i}", "artist": "ZayMusic", "album": f"Fixture album {(i + 1) // 2}", "albumId": f"fixture-album-{(i + 1) // 2}", "coverArt": f"al-fixture-{(i + 1) // 2}", "duration": 120 + i * 17, "track": (i - 1) % 2 + 1} for i in range(1, 9)]
PLAYLISTS = {"fixture-playlist": {"id": "fixture-playlist", "name": "Fixture playlist", "coverArt": "pl-fixture-playlist", "entry": SONGS[:3].copy(), "readonly": False}}
ARTISTS = [{"id": "fixture-artist", "name": "ZayMusic", "coverArt": "ar-fixture-artist", "albumCount": len(ALBUMS)}]
# Fixed palette so generated covers are recognisably artwork, not app placeholders.
PALETTE = [((236, 72, 99), (64, 24, 120)), ((255, 170, 60), (180, 40, 60)), ((40, 200, 180), (20, 60, 140)), ((120, 110, 255), (20, 20, 60)), ((240, 240, 230), (40, 120, 90))]
DESKTOP_PALETTE = PALETTE + [
    ((255, 120, 90), (110, 30, 90)), ((90, 200, 255), (20, 50, 110)),
    ((230, 200, 80), (80, 40, 20)), ((170, 240, 120), (20, 80, 60)),
    ((255, 140, 200), (70, 20, 80)), ((120, 220, 180), (20, 70, 90)),
    ((200, 180, 255), (40, 30, 110)),
]


def cover_png(key, size):
    """A deterministic striped cover with a disc, encoded without third-party imaging libraries."""
    size = max(16, min(size, 600))
    palette = DESKTOP_PALETTE if DESKTOP else PALETTE
    top, bottom = palette[zlib.crc32(key.encode()) % len(palette)]
    rows = []
    centre = size / 2
    for y in range(size):
        row = bytearray([0])
        for x in range(size):
            t = (x + y) / (2 * size)
            colour = [int(a + (b - a) * t) for a, b in zip(top, bottom)]
            if ((x + 2 * y) // max(4, size // 10)) % 2:
                colour = [min(255, c + 18) for c in colour]
            distance = ((x - centre) ** 2 + (y - centre) ** 2) ** 0.5
            if distance < size * 0.28:
                colour = [20, 20, 20] if distance > size * 0.06 else top
            row += bytes(colour)
        rows.append(bytes(row))
    def chunk(kind, data):
        return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data))
    return b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', size, size, 8, 2, 0, 0, 0)) + chunk(b'IDAT', zlib.compress(b''.join(rows))) + chunk(b'IEND', b'')


def render_desktop_cover(key, size):
    """Deterministic geometric artwork; Pillow is only imported for desktop fixtures."""
    try:
        from PIL import Image, ImageDraw
    except ImportError:
        return cover_png(key, size)
    digest = hashlib.sha256((key or '').encode()).digest()
    palette = DESKTOP_PALETTE
    top, bottom = palette[digest[0] % len(palette)]
    other = palette[digest[3] % len(palette)][0]
    luma = 0.299 * top[0] + 0.587 * top[1] + 0.114 * top[2]
    accent = (248, 244, 232) if luma < 145 else (24, 24, 32)
    mid = tuple((a + b) // 2 for a, b in zip(top, other))
    motif = digest[1] % 6
    bg = Image.new('RGB', (1, size))
    column = bg.load()
    for y in range(size):
        t = y / max(1, size - 1)
        column[0, y] = tuple(int(a + (b - a) * t) for a, b in zip(top, bottom))
    image = bg.resize((size, size))
    draw = ImageDraw.Draw(image)
    cx = cy = size / 2
    line = max(2, size // 48)
    if motif == 0:
        for radius, fill in ((0.44, None), (0.34, accent), (0.24, None), (0.14, mid)):
            r = size * radius
            draw.ellipse((cx - r, cy - r, cx + r, cy + r), fill=fill, outline=accent, width=line)
        r = size * 0.05
        draw.ellipse((cx - r, cy - r, cx + r, cy + r), fill=accent)
    elif motif == 1:
        step = max(6, size // 8)
        for i, offset in enumerate(range(-size, size * 2, step * 2)):
            draw.line((offset, 0, offset - size, size), fill=accent if i % 2 == 0 else mid, width=step)
        draw.ellipse((size * .18, size * .18, size * .82, size * .82), outline=bottom, width=line * 2)
    elif motif == 2:
        cells = 5 + digest[3] % 2
        step = size / cells
        for row in range(cells):
            for col in range(cells):
                if (row + col) % 2 == 0:
                    r = step * (0.2 + ((row * 3 + col) % 3) * 0.05)
                    x, y = (col + 0.5) * step, (row + 0.5) * step
                    draw.ellipse((x - r, y - r, x + r, y + r), fill=accent if (row - col) % 4 else mid)
    elif motif == 3:
        rays = 10 + digest[3] % 5
        ox = cx + (digest[4] % 5 - 2) * size * 0.04
        oy = cy + (digest[5] % 5 - 2) * size * 0.04
        reach = size * 1.3
        for i in range(0, rays, 2):
            a0 = math.pi * 2 * i / rays + 0.13
            a1 = a0 + math.pi / rays
            draw.polygon([(ox, oy), (ox + math.cos(a0) * reach, oy + math.sin(a0) * reach),
                          (ox + math.cos(a1) * reach, oy + math.sin(a1) * reach)], fill=accent)
        r = size * 0.16
        draw.ellipse((ox - r, oy - r, ox + r, oy + r), fill=mid, outline=bottom, width=line)
    elif motif == 4:
        for i in range(5):
            inset = size * (0.06 + i * 0.09)
            colour = accent if i % 2 == 0 else mid
            draw.polygon([(inset, size - inset), (size - inset, size - inset), (size / 2, inset)],
                         outline=colour, width=line)
        draw.line((size * .12, size * .86, size * .88, size * .14), fill=accent, width=line)
    else:
        blocks = 3
        span = size / blocks
        for i in range(blocks):
            left, right = i * span + size * .03, (i + 1) * span - size * .03
            top_y = size * (0.18 + (i % 2) * 0.12)
            colour = accent if i % 2 == 0 else mid
            radius = (right - left) / 2
            draw.rectangle((left, top_y + radius, right, size), fill=colour)
            draw.pieslice((left, top_y, right, top_y + radius * 2), 180, 360, fill=colour)
    buffer = io.BytesIO()
    image.save(buffer, format='PNG', optimize=False)
    return buffer.getvalue()


def desktop_cover_png(key, size):
    """Bounded, thread-safe cache around deterministic desktop cover generation."""
    key = key or ''
    size = max(16, min(size, 600))
    cache_key = (key, size)
    with COVER_LOCK:
        cached = COVER_CACHE.get(cache_key)
        if cached is not None:
            COVER_CACHE.move_to_end(cache_key)
            return cached
    png = render_desktop_cover(key, size)
    with COVER_LOCK:
        COVER_CACHE[cache_key] = png
        COVER_CACHE.move_to_end(cache_key)
        while len(COVER_CACHE) > COVER_CACHE_LIMIT:
            COVER_CACHE.popitem(last=False)
    return png


LOCK = Lock()
HOLD_COND = Condition()
HOLD_TIMEOUT = 30.0
HOLD_STATE = {'patterns': ()}
COVER_LOCK = Lock()
COVER_CACHE = OrderedDict()
COVER_CACHE_LIMIT = 128
DESKTOP_WAV_CACHE = OrderedDict()
DESKTOP_WAV_CACHE_LIMIT = 16
NEXT = 1
# --management-fixtures: richer settings/jobs/imports/discovery state for UI tests. Default
# behaviour (web, playlists, Swift checks) never touches anything below.
# --desktop-fixtures: desktop QA catalog with labels, Listen Later and rich mixed search.
MANAGEMENT = False
DESKTOP = False
DESKTOP_CONFIG = {'empty': False, 'fail': [], 'hold': []}
DESKTOP_ODETTE = 'UCodetteVossFixture00001'
DESKTOP_CINDER = 'UCcinderAtlasFixture0001'
VIDEO_ID = re.compile(r'[A-Za-z0-9_-]{6,64}')
PLAYLIST_ID = re.compile(r'[A-Za-z0-9_-]{1,128}')
REMOTE_ARTIST_ID = re.compile(r'ytartist:[A-Za-z0-9_-]+')
EXTRA_ARTIST = {"id": "fixture-artist-accent", "name": "Fixturé Ensemble", "coverArt": "ar-fixture-artist-accent", "albumCount": 0}
STATE = {}


def set_hold(patterns):
    hold = [item for item in patterns if item]
    DESKTOP_CONFIG['hold'] = hold
    with HOLD_COND:
        HOLD_STATE['patterns'] = tuple(hold)
        HOLD_COND.notify_all()


def wait_for_hold(path, raw_path):
    if not DESKTOP or path.startswith('/api/fetch/__fixture'):
        return
    with HOLD_COND:
        deadline = None
        while True:
            if not any(pattern and (pattern in path or pattern in raw_path)
                       for pattern in HOLD_STATE['patterns']):
                return
            if deadline is None:
                deadline = time.monotonic() + HOLD_TIMEOUT
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return
            HOLD_COND.wait(remaining)


def reset_management():
    """Fresh, fake-only state. Cookie text and OAuth device codes are never part of it."""
    STATE.clear()
    STATE.update({
        'events': [],
        'cookies': {'configured': True, 'verified': True, 'premium': True, 'message': 'Fixture account verified',
                    'checkedAt': 1767225600, 'updatedAt': 1767225600, 'browser': 'Fixture browser', 'selfRelogin': True,
                    'oauth': {'configured': True, 'connected': False}},
        'oauthPending': False,
        'jobs': [
            {'id': 'fixture-job-failed', 'videoId': 'fixtureFail1', 'status': 'failed', 'stage': 'download', 'progress': 0.35,
             'error': 'Fixture download failed', 'overrides': {'title': 'Fixture failed job', 'artist': 'ZayMusic'}, 'playlistIds': []},
            {'id': 'fixture-job-running', 'videoId': 'fixtureRun1', 'status': 'running', 'stage': 'downloading', 'progress': 0.5,
             'error': None, 'overrides': {'title': 'Fixture running job', 'artist': 'ZayMusic'}, 'playlistIds': []},
        ],
        'imports': [{'id': 'fixture-import', 'ytmPlaylistId': 'PLfixtureImport', 'name': 'Fixture import', 'playlistId': 'fixture-playlist',
                     'createdAt': '2026-01-01T00:00:00Z', 'updatedAt': '2026-01-01T00:00:00Z', 'items': [
                         {'videoId': 'fixtureImp1', 'title': 'Fixture import track', 'artist': 'ZayMusic', 'position': 0, 'status': 'done', 'songId': 'fixture-1', 'error': None},
                         {'videoId': 'fixtureImp2', 'title': 'Fixture import missing', 'artist': 'ZayMusic', 'position': 1, 'status': 'failed', 'error': 'Fixture track unavailable'}]}],
        # Insertion order is star order; timestamps make liked ordering observable.
        'starred': {'song': {f'fixture-{i}': f'2026-01-0{i}T00:00:00Z' for i in range(1, 5)},
                    'album': {'fixture-album-1': '2026-01-01T00:00:00Z', 'fixture-album-2': '2026-01-02T00:00:00Z'},
                    'artist': {'fixture-artist': '2026-01-01T00:00:00Z'}},
        'albumSaves': [],
        # Fake query strings only, so drivers can tell which search a reload repeated.
        'searches': [],
        'reports': [],
        'cookieLines': 0,
    })
    for item in STATE['imports']:
        recount(item)
    if DESKTOP:
        reset_desktop()


def recount(item):
    statuses = [track['status'] for track in item['items']]
    item.update(total=len(statuses), done=statuses.count('done'), failed=statuses.count('failed'),
                pending=len(statuses) - statuses.count('done') - statuses.count('failed'))
    return item


def normalize(text):
    return ''.join(c for c in unicodedata.normalize('NFD', text or '') if not unicodedata.combining(c)).lower().strip()


SILENCE = []


def silent_wav():
    """Ten minutes of 8-bit silence, long enough that UI drivers never race auto-advance."""
    if not SILENCE:
        buffer = io.BytesIO()
        with wave.open(buffer, 'wb') as f:
            f.setparams((1, 1, 4000, 0, 'NONE', 'not compressed'))
            f.writeframes(b'\x80' * 4000 * 600)
        SILENCE.append(buffer.getvalue())
    return SILENCE[0]


def wav_size(seconds):
    return 44 + 4000 * max(1, int(round(seconds)))


def desktop_wav(seconds):
    """Silent WAV matching a desktop fixture track duration, cached in memory."""
    seconds = max(1, min(int(round(seconds)), 3600))
    cached = DESKTOP_WAV_CACHE.get(seconds)
    if cached is not None:
        DESKTOP_WAV_CACHE.move_to_end(seconds)
        return cached
    buffer = io.BytesIO()
    with wave.open(buffer, 'wb') as f:
        f.setparams((1, 1, 4000, 0, 'NONE', 'not compressed'))
        f.writeframes(b'\x80' * 4000 * seconds)
    data = buffer.getvalue()
    DESKTOP_WAV_CACHE[seconds] = data
    while len(DESKTOP_WAV_CACHE) > DESKTOP_WAV_CACHE_LIMIT:
        DESKTOP_WAV_CACHE.popitem(last=False)
    return data


def starred(kind, item):
    stamp = STATE['starred'][kind].get(item['id'])
    return dict(item, starred=stamp) if stamp else dict(item)


def artists():
    return ARTISTS if DESKTOP else ARTISTS + [EXTRA_ARTIST]


def candidate(video, title, track=None, album='Fixture discovery album', art=''):
    return {'videoId': video, 'source': 'ytmusic', 'title': title, 'channel': 'ZayMusic', 'album': album, 'track': track,
            'durationSec': 180.0, 'thumbnails': [{'url': art, 'width': 300, 'height': 300}] if art else [], 'badges': [], 'score': 1.0,
            'url': f'https://www.youtube.com/watch?v={video}'}


def song_radio(field, host='127.0.0.1'):
    if DESKTOP and DESKTOP_CONFIG['empty']:
        return {'sources': [], 'candidates': []}
    exact = field('songId') == 'fixture-1' or field('videoId') == 'fixtureNew1'
    if not exact:
        if not DESKTOP or field('afterVideoId'):
            return {'sources': [], 'candidates': []}
        seed = (field('artist'), field('title'))
        return {'sources': ['ytm-song-radio'],
                'candidates': desktop_radio_pool(host, seed)}
    if field('afterVideoId') == 'fixtureRad2':
        more = [radio_candidate(video, host) for video in ('fixtureRad1', 'fixtureRad5', 'fixtureRad4')]
        return {'sources': ['ytm-song-radio'], 'candidates': more}
    if field('afterVideoId'):
        return {'sources': [], 'candidates': []}
    # Deliberately non-alphabetical, with a repeated row and the original seed.
    if DESKTOP:
        tracks = [radio_candidate(video, host) for video in
                  ('fixtureNew1', 'fixtureRad3', 'fixtureRad1', 'fixtureRad3', 'fixtureRad2')]
    else:
        tracks = [candidate('fixtureNew1', 'Fixture song 1')]
        tracks.extend(candidate(f'fixtureRad{i}', f'Radio track {i}') for i in (3, 1, 3, 2))
    return {'sources': ['ytm-song-radio'], 'candidates': tracks}


def discovery_album(art):
    return {'browseId': 'MPREfixture', 'title': 'Fixture discovery album', 'artist': 'ZayMusic', 'year': 2026,
            'thumbnails': [{'url': art, 'width': 300, 'height': 300}], 'score': 1.0, 'pinned': False}


def discovery_artist(art, full):
    def release(kind, number):
        key = f'MPRE{kind}{number}'
        return dict(discovery_album(art + key), browseId=key, title=f'Fixture {kind} {number}', year=2026 - number)

    return {
        'name': 'ZayMusic', 'browseId': 'UCfixture', 'monthlyListeners': '2.5M',
        'thumbnails': [{'url': art + 'artist', 'width': 300, 'height': 300}],
        'candidates': [candidate('fixtureNew1', 'Fixture discovery song', art=art + 'discovery')]
                      + [candidate(f'fixtureNew{n}', f'Popular song {n}', art=art + f'song{n}')
                         for n in range(2, 10 if full else 6)],
        'albums': [discovery_album(art + 'yt-album')] + [release('album', n) for n in range(2, 13 if full else 4)],
        'singles': [release('single', n) for n in range(1, 16 if full else 4)],
        'hasMore': not full,
    }


def album_tracks(art):
    return [candidate(f'fixtureAlb{n}', title, n, art=art) for n, title in
            enumerate(['Fixture discovery song', 'Fixture discovery interlude', 'Fixture discovery finale'], 1)]


def playlist_tracks(art):
    return [candidate(f'fixturePl{n}', f'Fixture YouTube track {n}', None, 'Fixture YouTube playlist', art) for n in range(1, 5)]


# ---- Desktop QA catalog (--desktop-fixtures) ----------------------------------------------
# A realistic, invented library with existing fixture IDs kept for radio, special search and
# playlist compatibility. Only used when --desktop-fixtures is passed.

DESKTOP_REMOTE = {
    DESKTOP_ODETTE: {
        'name': 'Odette Voss', 'listeners': '1.8M', 'art': 'ar-odette',
        'albums': [
            ('MPREodetteA1', 'Velvet Observatory', 2025),
            ('MPREodetteA2', 'Small Hours Atlas', 2024),
            ('MPREodetteA3', 'Copper Hymn', 2023),
            ('MPREodetteA4', 'North Window', 2022),
            ('MPREodetteA5', 'Glass Cartography', 2021),
            ('MPREodetteA6', 'Low Orbit Letters', 2020),
        ],
        'singles': [
            ('MPREodetteS1', 'Paper Moon Radio', 2026),
            ('MPREodetteS2', 'After the Orchard', 2025),
            ('MPREodetteS3', 'Salt & Signal', 2024),
            ('MPREodetteE1', 'Night Atlas EP', 2026),
        ],
        'ep_ids': ['MPREodetteE1'],
        'tracks': {
            'MPREodetteA1': [('odetteVid01', 'Velvet Observatory', 234), ('odetteVid02', 'Marble Season', 198)],
            'MPREodetteA2': [('odetteVid03', 'Small Hours', 221), ('odetteVid04', 'Quiet Comet', 256)],
            'MPREodetteA3': [('odetteVid05', 'Copper Hymn', 214)],
            'MPREodetteA4': [('odetteVid06', 'North Window', 247)],
            'MPREodetteA5': [('odetteVid07', 'Glass Cartography', 209), ('odetteVid08', 'Low Orbit', 232)],
            'MPREodetteA6': [('odetteVid09', 'Low Orbit Letters', 217)],
            'MPREodetteS1': [('odetteSng01', 'Paper Moon Radio', 202)],
            'MPREodetteS2': [('odetteSng02', 'After the Orchard', 188)],
            'MPREodetteS3': [('odetteSng03', 'Salt & Signal', 211)],
            'MPREodetteE1': [('odetteEpg01', 'Night Atlas', 226), ('odetteEpg02', 'Morning Comet', 204)],
        },
        'popular': ['odetteVid01', 'odetteVid02', 'odetteVid03', 'odetteVid04', 'odetteVid05', 'odetteVid06'],
        'video_extra': [('odetteVidV1', 'Velvet Observatory', 'Velvet Observatory', 2025, 234)],
    },
    DESKTOP_CINDER: {
        'name': 'Cinder Atlas', 'listeners': '640K', 'art': 'ar-cinder',
        'albums': [
            ('MPREcinderA1', 'Solar Arcade', 2024),
            ('MPREcinderA2', 'Glass Satellites', 2022),
        ],
        'singles': [
            ('MPREcinderS1', 'Harbor Ghost', 2026),
            ('MPREcinderS2', 'Low Signal', 2025),
        ],
        'ep_ids': [],
        'tracks': {
            'MPREcinderA1': [('cinderVid01', 'Solar Arcade', 224), ('cinderVid02', 'Arcade Lights', 203)],
            'MPREcinderA2': [('cinderVid03', 'Glass Satellites', 241)],
            'MPREcinderS1': [('cinderVid04', 'Harbor Ghost', 195)],
            'MPREcinderS2': [('cinderVid05', 'Low Signal', 218)],
        },
        'popular': ['cinderVid01', 'cinderVid02', 'cinderVid03', 'cinderVid04'],
        'video_extra': [],
    },
}

DESKTOP_RADIO_META = {
    'fixtureNew1': ('Low Tide Radio', 'Marlowe & The Tide', 'Live at Harbor Hall', 240),
    'fixtureRad1': ('Arcade Rain', 'The Kestrel Arcade', 'Neon Orchard', 215),
    'fixtureRad2': ('Static Bloom', 'Noor Halabi', 'Paper Lanterns', 234),
    'fixtureRad3': ('Neon Orchard', 'The Kestrel Arcade', 'Neon Orchard', 241),
    'fixtureRad4': ('Quiet Machines', 'Vesper Lind', 'Quiet Machines', 225),
    'fixtureRad5': ('Copper Weather', 'Marlowe & The Tide', 'Copper Weather', 228),
}
DESKTOP_DISCOVERY_DURATIONS = {
    'dskVidLT001': 212, 'dskTrkSB001': 234, 'dskVidSB001': 234,
    'dskTrkNO001': 246, 'dskTrkKA001': 252,
}


def desktop_catalog():
    artists = [
        {"id": "fixture-artist", "name": "Marlowe & The Tide", "coverArt": "ar-fixture-artist", "albumCount": 4},
        {"id": "fixture-artist-accent", "name": "Inés Verano", "coverArt": "ar-fixture-artist-accent", "albumCount": 1},
        {"id": "fixture-artist-noor", "name": "Noor Halabi", "coverArt": "ar-fixture-artist-noor", "albumCount": 2},
        {"id": "fixture-artist-kestrel", "name": "The Kestrel Arcade", "coverArt": "ar-fixture-artist-kestrel", "albumCount": 2},
        {"id": "fixture-artist-vesper", "name": "Vesper Lind", "coverArt": "ar-fixture-artist-vesper", "albumCount": 1},
    ]
    album_rows = [
        ("fixture-album-1", "Lanterns on the Pier", "fixture-artist", 2024, ["album"], "Indie Rock", "2024-04-12T00:00:00Z", "al-fixture-1", 18),
        ("fixture-album-2", "Copper Weather", "fixture-artist", 2025, ["album"], "Indie Rock", "2025-02-07T00:00:00Z", "al-fixture-2", 15),
        ("fixture-album-3", "The Long Ferry", "fixture-artist", 2026, ["album"], "Indie Rock", "2026-01-16T00:00:00Z", "al-fixture-3", 13),
        ("fixture-album-4", "Glasshouse Tides", "fixture-artist", 2026, ["ep"], "Indie Folk", "2026-11-06T00:00:00Z", "al-fixture-4", 21),
        ("fixture-album-ines-1", "Cuerdas de Sal", "fixture-artist-accent", 2025, ["album"], "Latin Alternative", "2025-06-20T00:00:00Z", "al-fixture-album-ines-1", 12),
        ("fixture-album-noor-1", "Paper Lanterns", "fixture-artist-noor", 2023, ["album"], "Art Pop", "2023-09-15T00:00:00Z", "al-fixture-album-noor-1", 24),
        ("fixture-album-noor-2", "Salt Glass", "fixture-artist-noor", 2025, ["ep"], "Electronic", "2025-08-22T00:00:00Z", "al-fixture-album-noor-2", 10),
        ("fixture-album-kestrel-1", "Neon Orchard", "fixture-artist-kestrel", 2024, ["album"], "Synth Pop", "2024-10-04T00:00:00Z", "al-fixture-album-kestrel-1", 22),
        ("fixture-album-kestrel-2", "Midnight Freight", "fixture-artist-kestrel", 2026, ["ep"], "Electronic", "2026-09-18T00:00:00Z", "al-fixture-album-kestrel-2", 16),
        ("fixture-album-vesper-1", "Quiet Machines", "fixture-artist-vesper", 2025, ["album"], "Ambient Folk", "2025-03-14T00:00:00Z", "al-fixture-album-vesper-1", 14),
    ]
    albums = []
    for aid, name, artist_id, year, types, genre, created, cover, plays in album_rows:
        artist = next(a for a in artists if a['id'] == artist_id)
        albums.append({'id': aid, 'name': name, 'artist': artist['name'], 'artistId': artist_id, 'coverArt': cover,
                       'year': year, 'releaseTypes': types, 'genre': genre, 'created': created, 'playCount': plays})
    songs = []

    def add_song(sid, title, album_id, duration, track, plays=10, credits=None):
        album = next(a for a in albums if a['id'] == album_id)
        artist = next(a for a in artists if a['id'] == album['artistId'])
        songs.append({
            'id': sid, 'title': title, 'artist': artist['name'], 'artistId': artist['id'],
            'album': album['name'], 'albumId': album_id, 'coverArt': album['coverArt'],
            'duration': duration, 'track': track, 'discNumber': 1, 'year': album['year'],
            'genre': album['genre'], 'suffix': 'wav', 'contentType': 'audio/wav', 'size': wav_size(duration),
            'playCount': plays, 'artists': credits or [{'id': artist['id'], 'name': artist['name']}],
        })

    add_song('fixture-1', 'Low Tide Radio', 'fixture-album-1', 212, 1, 42)
    add_song('fixture-2', 'Salt on the Window', 'fixture-album-1', 245, 2, 14)
    add_song('fixture-3', 'Copper Weather', 'fixture-album-2', 228, 1, 19)
    add_song('fixture-4', 'Paper Boats', 'fixture-album-2', 177, 2, 29)
    add_song('fixture-5', 'Northbound Ferry', 'fixture-album-3', 261, 1, 12)
    add_song('fixture-6', 'Harbor Lights Fade', 'fixture-album-3', 302, 2, 9)
    add_song('fixture-7', 'Glasshouse Tides', 'fixture-album-4', 203, 1, 23)
    add_song('fixture-8', 'Undertow', 'fixture-album-4', 236, 2, 8)
    add_song('fixture-song-ines-1', 'Cuerdas de Sal', 'fixture-album-ines-1', 221, 1, 11)
    add_song('fixture-song-ines-2', 'Ventana Azul', 'fixture-album-ines-1', 252, 2, 21)
    add_song('fixture-song-ines-3', 'Mar de Noche', 'fixture-album-ines-1', 198, 3, 7)
    add_song('fixture-song-noor-1', 'Paper Lanterns', 'fixture-album-noor-1', 206, 1, 16)
    add_song('fixture-song-noor-2', 'Static Bloom', 'fixture-album-noor-1', 234, 2, 37)
    add_song('fixture-song-noor-3', 'Midnight Market', 'fixture-album-noor-1', 248, 3, 13)
    add_song('fixture-song-noor-4', 'Salt Glass', 'fixture-album-noor-2', 192, 1, 10)
    add_song('fixture-song-noor-5', 'Open Window', 'fixture-album-noor-2', 213, 2, 6)
    add_song('fixture-song-kestrel-1', 'Neon Orchard', 'fixture-album-kestrel-1', 241, 1, 25)
    add_song('fixture-song-kestrel-2', 'Arcade Rain', 'fixture-album-kestrel-1', 215, 2, 18)
    add_song('fixture-song-kestrel-3', 'Ferris Wheel Ghost', 'fixture-album-kestrel-1', 223, 3, 9)
    add_song('fixture-song-kestrel-4', 'Last Token', 'fixture-album-kestrel-1', 196, 4, 12)
    add_song('fixture-song-kestrel-5', 'Midnight Freight', 'fixture-album-kestrel-2', 259, 1, 14)
    add_song('fixture-song-kestrel-6', 'Platform Nine', 'fixture-album-kestrel-2', 207, 2, 11,
             credits=[{'id': 'fixture-artist-kestrel', 'name': 'The Kestrel Arcade'},
                      {'id': 'fixture-artist-vesper', 'name': 'Vesper Lind'}])
    add_song('fixture-song-vesper-1', 'Quiet Machines', 'fixture-album-vesper-1', 225, 1, 15)
    add_song('fixture-song-vesper-2', 'Glass Winter', 'fixture-album-vesper-1', 238, 2, 5)
    # Listen Later stream-only inbox tracks: in the library, not in a label or saved album.
    for sid, title, artist, aid, album, art, duration, track, genre, plays in [
        ('fixture-stream-1', 'Harbor Static', 'Marlowe & The Tide', 'fixture-artist', 'Listen Later Inbox', 'al-fixture-stream-1', 198, 1, 'Indie Rock', 4),
        ('fixture-stream-2', 'Paper Kites', 'Noor Halabi', 'fixture-artist-noor', 'Listen Later Inbox', 'al-fixture-stream-2', 247, 2, 'Art Pop', 3),
    ]:
        songs.append({
            'id': sid, 'title': title, 'artist': artist, 'artistId': aid, 'album': album,
            'albumId': 'fixture-stream-inbox', 'coverArt': art, 'duration': duration, 'track': track,
            'discNumber': 1, 'year': 2026, 'genre': genre, 'suffix': 'wav', 'contentType': 'audio/wav',
            'size': wav_size(duration), 'playCount': plays, 'artists': [{'id': aid, 'name': artist}],
        })

    def entries(ids):
        return [dict(next(s for s in songs if s['id'] == key)) for key in ids]

    playlists = {
        'fixture-playlist': {
            'id': 'fixture-playlist', 'name': 'Harbor Drive', 'coverArt': 'pl-fixture-playlist',
            'entry': entries(['fixture-1', 'fixture-7', 'fixture-song-noor-2', 'fixture-song-kestrel-1']),
            'readonly': False, 'created': '2026-01-04T08:00:00Z', 'changed': '2026-01-12T09:00:00Z',
        },
        'label-kitchen-morning': {
            'id': 'label-kitchen-morning', 'name': 'Kitchen Morning', 'coverArt': 'pl-label-kitchen-morning',
            'entry': entries(['fixture-1', 'fixture-2', 'fixture-song-noor-1', 'fixture-song-ines-2']),
            'readonly': False, 'created': '2026-01-06T07:30:00Z', 'changed': '2026-01-09T08:10:00Z',
        },
        'label-rainy-window': {
            'id': 'label-rainy-window', 'name': 'Rainy Window', 'coverArt': 'pl-label-rainy-window',
            'entry': entries(['fixture-2', 'fixture-song-noor-2', 'fixture-song-vesper-1', 'fixture-song-kestrel-5']),
            'readonly': False, 'created': '2026-01-07T16:00:00Z', 'changed': '2026-01-10T19:20:00Z',
        },
        'label-empty-draft': {
            'id': 'label-empty-draft', 'name': 'Empty Draft', 'coverArt': 'pl-label-empty-draft',
            'entry': [], 'readonly': False, 'created': '2026-01-11T10:00:00Z', 'changed': '2026-01-11T10:00:00Z',
        },
        'label-sunday-ferry': {
            'id': 'label-sunday-ferry', 'name': 'Sunday Ferry', 'coverArt': 'pl-label-sunday-ferry',
            'entry': entries(['fixture-3', 'fixture-4', 'fixture-1']),
            'readonly': False, 'created': '2026-01-08T11:00:00Z', 'changed': '2026-01-11T12:15:00Z',
        },
    }
    return songs, albums, artists, playlists


def desktop_now():
    return time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())


def desktop_refresh_album_stats():
    for album in ALBUMS:
        tracks = [s for s in SONGS if s.get('albumId') == album['id']]
        album['songCount'] = len(tracks)
        album['duration'] = sum(s.get('duration', 0) for s in tracks)
    for artist in ARTISTS:
        artist['albumCount'] = sum(1 for a in ALBUMS if a.get('artistId') == artist['id'])


def reset_desktop():
    global SONGS, ALBUMS, ARTISTS, PLAYLISTS, DESKTOP_CONFIG
    DESKTOP_CONFIG = {'empty': False, 'fail': [], 'hold': []}
    set_hold([])
    SONGS, ALBUMS, ARTISTS, PLAYLISTS = desktop_catalog()
    desktop_refresh_album_stats()
    STATE['desktopSources'] = ['fixture-stream-1', 'fixture-stream-2']
    STATE['desktopDismissed'] = []
    STATE['desktopTrash'] = {}
    STATE['desktopHistory'] = [
        {'id': 'fixture-4', 'period': '2026-12'},
        {'id': 'fixture-song-noor-2', 'period': '2026-12'},
        {'id': 'fixture-1', 'period': '2026-12'},
        {'id': 'fixture-song-kestrel-1', 'period': '2026-11'},
        {'id': 'fixture-song-ines-2', 'period': '2026-11'},
    ]
    STATE['desktopFollowed'] = [{'id': f'ytartist:{DESKTOP_ODETTE}', 'name': 'Odette Voss', 'artKey': 'ar-odette'}]
    STATE['desktopVideos'] = {'yt:dskVidLT001': 'fixture-1'}
    STATE['desktopLater'] = [{
        'id': 'yt:fixtureLtr1', 'video': 'fixtureLtr1', 'title': 'Night Ferry (Live)',
        'artist': 'Marlowe & The Tide', 'duration': 218, 'album': 'Live at Harbor Hall', 'track': None,
    }]
    STATE['starred'] = {
        'song': {
            'fixture-song-ines-2': '2025-12-28T11:20:00Z',
            'fixture-song-kestrel-1': '2026-01-02T21:45:00Z',
            'fixture-4': '2026-01-05T07:15:00Z',
            'fixture-song-noor-2': '2026-01-09T18:30:00Z',
            'fixture-1': '2026-01-12T09:00:00Z',
        },
        'album': {
            'fixture-album-kestrel-1': '2026-01-03T00:00:00Z',
            'fixture-album-noor-1': '2026-01-08T00:00:00Z',
            'fixture-album-1': '2026-01-10T00:00:00Z',
        },
        'artist': {
            'fixture-artist-accent': '2026-01-06T00:00:00Z',
            'fixture-artist': '2026-01-11T00:00:00Z',
        },
    }


def desktop_song(song_id):
    return next((s for s in SONGS if s['id'] == song_id), None)


def desktop_album(album_id):
    return next((a for a in ALBUMS if a['id'] == album_id), None)


def desktop_artist(artist_id):
    return next((a for a in ARTISTS if a['id'] == artist_id), None)


def desktop_duration_for(key):
    if not key:
        return None
    song = desktop_song(key)
    if song and song.get('duration'):
        return float(song['duration'])
    if key.startswith('yt:'):
        key = key[3:]
    if key in DESKTOP_RADIO_META:
        return float(DESKTOP_RADIO_META[key][3])
    if key in DESKTOP_DISCOVERY_DURATIONS:
        return float(DESKTOP_DISCOVERY_DURATIONS[key])
    for info in DESKTOP_REMOTE.values():
        for tracks in info['tracks'].values():
            for video, _, duration in tracks:
                if video == key:
                    return float(duration)
        for video, _, _, _, duration in info.get('video_extra', ()):
            if video == key:
                return float(duration)
    mapped = STATE.get('desktopVideos', {}).get('yt:' + key)
    if mapped:
        song = desktop_song(mapped)
        if song and song.get('duration'):
            return float(song['duration'])
    for item in STATE.get('desktopLater', []):
        if key in (item.get('video'), item.get('id'), str(item.get('id', '')).removeprefix('yt:')):
            duration = item.get('duration')
            if isinstance(duration, (int, float)) and duration > 0:
                return float(duration)
    return None


def desktop_wav_request(url, endpoint, field):
    duration = None
    if endpoint == 'stream' and field('id') == 'fixture-tail':
        # Large enough that the two range requests leave a gap. The last
        # sample above the threshold ends at 28s in a 32s recording.
        data = io.BytesIO()
        with wave.open(data, 'wb') as f:
            f.setparams((1, 2, 16000, 0, 'NONE', 'not compressed'))
            f.writeframes(bytes(27 * 32000) + b'\x00\x10' * 16000 + bytes(4 * 32000))
        return data.getvalue()
    if url.path.startswith('/api/fetch/preview/'):
        try:
            requested = float(field('duration'))
        except (TypeError, ValueError):
            requested = 0
        duration = requested if math.isfinite(requested) and requested > 0 else desktop_duration_for(
            unquote(url.path.removeprefix('/api/fetch/preview/')))
    elif endpoint in ('stream', 'download'):
        duration = desktop_duration_for(field('id'))
    return desktop_wav(duration if duration and duration > 0 else 600)


def art_base(host):
    return f"http://{host or '127.0.0.1'}/rest/getCoverArt?size=300&id="


def desktop_candidate(video, title, channel, album, duration, track=None, art='', source='ytmusic'):
    return {'videoId': video, 'source': source, 'title': title, 'channel': channel, 'album': album,
            'track': track, 'durationSec': float(duration),
            'thumbnails': [{'url': art, 'width': 300, 'height': 300}] if art else [],
            'badges': [], 'score': 1.0, 'url': f'https://www.youtube.com/watch?v={video}'}


def desktop_video_for_song(song_id):
    for key, value in STATE.get('desktopVideos', {}).items():
        if value == song_id and key.startswith('yt:'):
            return key[3:]
    return None


def desktop_homes():
    homes = set()
    for playlist in PLAYLISTS.values():
        for entry in playlist.get('entry', []):
            if entry.get('id'):
                homes.add(entry['id'])
    saved_albums = set(STATE['starred']['album'])
    for song in SONGS:
        if song.get('albumId') in saved_albums:
            homes.add(song['id'])
    return homes


def desktop_sources():
    return [key for key in STATE.get('desktopSources', []) if desktop_song(key)]


def desktop_stream_only():
    homes = desktop_homes()
    return sorted(set(desktop_sources()) - homes)


def desktop_label_rows():
    rows = []
    for playlist in PLAYLISTS.values():
        ids = [entry['id'] for entry in playlist.get('entry', [])]
        rows.append({
            'id': playlist['id'], 'name': playlist['name'], 'coverArt': playlist.get('coverArt', f'pl-{playlist["id"]}'),
            'songIds': ids, 'songCount': len(ids),
            'duration': sum((desktop_song(key) or {}).get('duration', 0) for key in ids),
            'created': playlist.get('created'), 'changed': playlist.get('changed'),
            'readonly': playlist.get('readonly', False),
        })
    return rows


def desktop_album_view(album):
    tracks = [s for s in SONGS if s.get('albumId') == album['id']]
    out = dict(album, songCount=len(tracks), duration=sum(s.get('duration', 0) for s in tracks))
    return starred('album', out)


def desktop_artist_view(artist):
    out = dict(artist, albumCount=sum(1 for a in ALBUMS if a.get('artistId') == artist['id']))
    return starred('artist', out)


def desktop_playlist_view(playlist, include_entry=True):
    ids = [entry['id'] for entry in playlist.get('entry', [])]
    entries = [starred('song', dict(desktop_song(key) or {'id': key, 'title': key})) for key in ids]
    out = {
        'id': playlist['id'], 'name': playlist['name'],
        'coverArt': playlist.get('coverArt', f'pl-{playlist["id"]}'),
        'readonly': playlist.get('readonly', False), 'created': playlist.get('created'),
        'changed': playlist.get('changed'), 'owner': 'fixture', 'public': False,
        'songCount': len(entries), 'duration': sum(s.get('duration', 0) for s in entries),
    }
    if include_entry:
        out['entry'] = entries
    return out


def desktop_followed_view(host):
    rows = []
    for row in STATE.get('desktopFollowed', []):
        item = {'id': row['id'], 'name': row['name']}
        artwork = row.get('artworkUrl')
        if not artwork and row.get('artKey'):
            artwork = art_base(host) + row['artKey']
        if artwork:
            item['artworkUrl'] = artwork
        rows.append(item)
    return rows


def desktop_update_playlist_meta(playlist):
    playlist['changed'] = desktop_now()


def desktop_preview_item(preview, host):
    video = preview.get('video') or preview['id'].removeprefix('yt:')
    query = urlencode({'title': preview.get('title', ''), 'artist': preview.get('artist', ''),
                       'duration': preview.get('duration', 0)})
    item = {
        'id': preview['id'], 'title': preview.get('title', ''), 'artist': preview.get('artist', ''),
        'duration': preview.get('duration', 0),
        'previewUrl': f'/api/fetch/preview/{video}?{query}',
        'artworkUrl': art_base(host) + video,
    }
    if preview.get('album'):
        item['album'] = preview['album']
    if preview.get('track') is not None:
        item['track'] = preview['track']
    return item


def desktop_snapshot(host, listen_later=True):
    if DESKTOP_CONFIG['empty']:
        data = {'songs': [], 'labels': [], 'albums': [], 'artists': [], 'removed': [], 'singleIds': [],
                'listeningHistory': []}
        if listen_later:
            data['listenLater'] = {'streamOnlyIds': [], 'items': [], 'videos': {}}
        data['revision'] = hashlib.sha256(json.dumps(data, sort_keys=True).encode()).hexdigest()
        return data
    homes = desktop_homes()
    sources = desktop_sources()
    streams = sorted((set(sources) & {s['id'] for s in SONGS}) - homes)
    active = homes | (set(sources) if listen_later else set())
    songs = []
    for song in SONGS:
        if song['id'] not in active:
            continue
        item = dict(song)
        stamp = STATE['starred']['song'].get(song['id'])
        if stamp:
            item['starred'] = stamp
        video = desktop_video_for_song(song['id'])
        if video:
            item['sourceVideoId'] = video
        songs.append(item)
    labels = desktop_label_rows()
    albums = [desktop_album_view(album) for _, album in sorted(
        ((STATE['starred']['album'].get(a['id']), a) for a in ALBUMS if a['id'] in STATE['starred']['album']),
        key=lambda pair: pair[0], reverse=True)]
    artists = [desktop_artist_view(artist) for _, artist in sorted(
        ((STATE['starred']['artist'].get(a['id']), a) for a in ARTISTS if a['id'] in STATE['starred']['artist']),
        key=lambda pair: pair[0], reverse=True)] + desktop_followed_view(host)
    removed = sorted(key for key in STATE.get('desktopTrash', {}) if key not in active)
    data = {
        'songs': songs, 'labels': labels, 'albums': albums, 'artists': artists,
        'removed': removed, 'singleIds': [], 'listeningHistory': STATE.get('desktopHistory', []),
    }
    if listen_later:
        items = [desktop_preview_item(p, host) for p in STATE.get('desktopLater', [])]
        dismissed = set(STATE.get('desktopDismissed', []))
        stream_set = set(streams)
        for key in sources:
            if key in dismissed or key not in stream_set:
                continue
            items.append({'id': key})
        data['listenLater'] = {
            'streamOnlyIds': streams, 'items': items,
            'videos': {key: value for key, value in STATE.get('desktopVideos', {}).items() if value in active},
        }
    data['revision'] = hashlib.sha256(json.dumps(data, sort_keys=True).encode()).hexdigest()
    return data


def desktop_remote_model(host):
    base = art_base(host)
    model = {'artists': {}, 'artist_albums': {}, 'artist_singles': {}, 'artist_candidates': {},
             'albums': {}, 'extra_videos': []}
    for browse, info in DESKTOP_REMOTE.items():
        name = info['name']
        model['artists'][browse] = {'name': name, 'listeners': info['listeners'], 'artKey': info['art']}
        videos = {}
        for group, relkey, kind in (('artist_albums', 'albums', 'album'), ('artist_singles', 'singles', 'single')):
            rows = []
            for bid, title, year in info[relkey]:
                rtype = 'EP' if bid in info.get('ep_ids', ()) else ('Album' if kind == 'album' else 'Single')
                rel = {'browseId': bid, 'title': title, 'artist': name, 'year': year,
                       'thumbnails': [{'url': base + bid, 'width': 300, 'height': 300}],
                       'score': 1.0, 'pinned': False, 'releaseType': rtype,
                       'releaseTypes': ['ep'] if rtype == 'EP' else (['album'] if kind == 'album' else ['single'])}
                tracks = []
                for number, (video, vtitle, duration) in enumerate(info['tracks'].get(bid, []), 1):
                    item = desktop_candidate(video, vtitle, name, title, duration, track=number, art=base + video)
                    item['year'] = year
                    item['artistBrowseIds'] = [browse]
                    tracks.append(item)
                    videos[video] = item
                model['albums'][bid] = dict(rel, tracks=tracks, artistBrowseId=browse)
                rows.append(rel)
            model[group][browse] = rows
        popular = [videos[video] for video in info.get('popular', []) if video in videos]
        if not popular:
            seen = set()
            for rel in model['artist_albums'][browse] + model['artist_singles'][browse]:
                for item in model['albums'][rel['browseId']]['tracks']:
                    if item['videoId'] not in seen:
                        seen.add(item['videoId'])
                        popular.append(item)
        model['artist_candidates'][browse] = popular
        for video, title, album, year, duration in info.get('video_extra', []):
            item = desktop_candidate(video, title, name, album, duration, art=base + video, source='youtube')
            item['year'] = year
            model['extra_videos'].append(item)
    return model


def desktop_release_result(rel):
    return {key: rel[key] for key in ('browseId', 'title', 'artist', 'year', 'thumbnails', 'score',
                                      'pinned', 'releaseType', 'releaseTypes') if key in rel}


def desktop_discovery_candidates(host):
    base = art_base(host)
    return [
        desktop_candidate('fixtureNew1', 'Low Tide Radio', 'Marlowe & The Tide', 'Live at Harbor Hall', 240, art=base + 'fixtureNew1'),
        desktop_candidate('dskVidLT001', 'Low Tide Radio', 'Marlowe & The Tide', None, 212, art=base + 'dskVidLT001', source='youtube'),
        desktop_candidate('dskTrkSB001', 'Static Bloom', 'Noor Halabi', 'Paper Lanterns', 234, art=base + 'dskTrkSB001'),
        desktop_candidate('dskVidSB001', 'Static Bloom', 'Noor Halabi', None, 234, art=base + 'dskVidSB001', source='youtube'),
        desktop_candidate('dskTrkNO001', 'Northbound Ferry (Acoustic)', 'Marlowe & The Tide', 'Ferry Sessions', 246, art=base + 'dskTrkNO001'),
        desktop_candidate('dskTrkKA001', 'Neon Orchard (Live)', 'The Kestrel Arcade', 'Orchard Live', 252, art=base + 'dskTrkKA001'),
    ]


def desktop_text_matches(query, *values):
    needle = normalize(query)
    if not needle:
        return False
    text = ' '.join(normalize(value) for value in values if value is not None)
    tokens = [token for token in needle.split() if token]
    return needle in text or all(token in text for token in tokens)


def desktop_suggestions(host, query, limit=8):
    if not query:
        return []
    model = desktop_remote_model(host)
    names = []
    names.extend(info['name'] for info in model['artists'].values())
    names.extend(rel['title'] for rel in model['albums'].values())
    names.extend(song['title'] for song in SONGS)
    names.extend(artist['name'] for artist in ARTISTS)
    seen = []
    for name in names:
        if name and desktop_text_matches(query, name) and name not in seen:
            seen.append(name)
    if not seen:
        seen = ['Odette Voss', 'Static Bloom', 'Low Tide Radio', 'Neon Orchard']
    return seen[:limit]


def desktop_search(host, query):
    if DESKTOP_CONFIG['empty']:
        return {'candidates': [], 'albums': [], 'artists': [], 'searchOrder': [],
                'correction': None, 'suggestions': []}
    model = desktop_remote_model(host)
    artists, albums, order = [], [], []
    for browse, info in model['artists'].items():
        if desktop_text_matches(query, info['name']):
            artists.append({'browseId': browse, 'name': info['name'],
                            'thumbnails': [{'url': art_base(host) + info['artKey'], 'width': 300, 'height': 300}]})
            order.append({'type': 'artist', 'id': browse})
    matched_albums = [rel for rel in model['albums'].values()
                      if desktop_text_matches(query, rel['title'], rel['artist'], str(rel.get('year') or ''))]
    for rel in matched_albums[:6]:
        albums.append(desktop_release_result(rel))
        order.append({'type': 'album', 'id': rel['browseId']})
    pool = desktop_discovery_candidates(host)
    for browse in model['artists']:
        pool.extend(model['artist_candidates'][browse])
    pool.extend(model['extra_videos'])
    candidates, seen = [], set()
    for item in pool:
        if item['videoId'] in seen:
            continue
        if desktop_text_matches(query, item['title'], item['channel'], item.get('album')):
            seen.add(item['videoId'])
            candidates.append(item)
            order.append({'type': 'song', 'id': item['videoId']})
    correction = None if (candidates or albums or artists or normalize(query) == 'qzvxnonexistent') else {
        'artist': 'Noor Halabi', 'title': 'Static Bloom'}
    return {
        'candidates': candidates[:20], 'albums': albums, 'artists': artists,
        'searchOrder': order[:30], 'correction': correction,
        'suggestions': desktop_suggestions(host, query),
    }


def desktop_artist_page(host, browse, full, wait_for_songs):
    model = desktop_remote_model(host)
    if browse not in model['artists']:
        return None
    info = model['artists'][browse]
    albums = model['artist_albums'][browse]
    singles = model['artist_singles'][browse]
    if not full:
        albums, singles = albums[:4], singles[:3]
    candidates = model['artist_candidates'][browse]
    pending = False
    if full and not wait_for_songs:
        candidates = candidates[:4]
        pending = True
    result = {
        'name': info['name'], 'browseId': browse, 'monthlyListeners': info['listeners'],
        'thumbnails': [{'url': art_base(host) + info['artKey'], 'width': 300, 'height': 300}],
        'candidates': candidates, 'albums': albums, 'singles': singles, 'hasMore': not full,
    }
    if pending:
        result['popularPending'] = True
    return result


def desktop_remote_album(host, browse):
    model = desktop_remote_model(host)
    rel = model['albums'].get(browse)
    if not rel:
        return None
    return {'album': desktop_release_result(rel), 'candidates': rel['tracks']}


def radio_candidate(video, host):
    if not DESKTOP:
        title = 'Fixture song 1' if video == 'fixtureNew1' else f'Radio track {video.removeprefix("fixtureRad")}'
        return candidate(video, title)
    title, channel, album, duration = DESKTOP_RADIO_META.get(video, (video, 'Fixture Artist', '', 180))
    return desktop_candidate(video, title, channel, album, duration, art=art_base(host) + video)


def desktop_radio_pool(host, exclude=None):
    videos = ['fixtureRad3', 'fixtureRad1', 'fixtureRad2', 'fixtureRad5', 'fixtureRad4', 'fixtureNew1']
    pool = [radio_candidate(video, host) for video in videos]
    if exclude:
        artist, title = normalize(exclude[0]), normalize(exclude[1])
        filtered = [item for item in pool if not (normalize(item['channel']) == artist and normalize(item['title']) == title)]
        if filtered:
            return filtered
    return pool


def desktop_rest(self, endpoint, params, field, body):
    empty = DESKTOP_CONFIG['empty']

    if endpoint == 'getStarred2':
        if empty:
            return 200, {'starred2': {'song': [], 'album': [], 'artist': []}}
        songs, albums, artists = [], [], []
        for song_id, _ in sorted(STATE['starred']['song'].items(), key=lambda pair: pair[1], reverse=True):
            song = desktop_song(song_id)
            if song:
                songs.append(starred('song', song))
        for album_id, _ in sorted(STATE['starred']['album'].items(), key=lambda pair: pair[1], reverse=True):
            album = desktop_album(album_id)
            if album:
                albums.append(desktop_album_view(album))
        for artist_id, _ in sorted(STATE['starred']['artist'].items(), key=lambda pair: pair[1], reverse=True):
            artist = desktop_artist(artist_id)
            if artist:
                artists.append(desktop_artist_view(artist))
        return 200, {'starred2': {'song': songs, 'album': albums, 'artist': artists}}
    if endpoint == 'search3' and empty:
        return 200, {'searchResult3': {'song': [], 'album': [], 'artist': []}}
    if endpoint == 'getAlbum':
        if empty:
            return 404, {'message': 'Unknown fixture album'}
        album = desktop_album(field('id'))
        if not album:
            return 404, {'message': 'Unknown fixture album'}
        out = desktop_album_view(album)
        out['song'] = sorted([starred('song', s) for s in SONGS if s.get('albumId') == album['id']],
                             key=lambda s: (s.get('discNumber') or 1, s.get('track') or 0))
        return 200, {'album': out}
    if endpoint == 'getArtist':
        if empty:
            return 404, {'message': 'Unknown fixture artist'}
        artist = desktop_artist(field('id'))
        if not artist:
            return 404, {'message': 'Unknown fixture artist'}
        out = desktop_artist_view(artist)
        out['album'] = [desktop_album_view(a) for a in ALBUMS if a.get('artistId') == artist['id']]
        return 200, {'artist': out}
    if endpoint == 'getArtists':
        if empty:
            return 200, {'artists': {'index': []}}
        groups = {}
        for artist in ARTISTS:
            letter = unicodedata.normalize('NFD', artist['name'])[:1].upper()
            groups.setdefault(letter, []).append(desktop_artist_view(artist))
        index = [{'name': letter, 'artist': sorted(rows, key=lambda a: a['name'].casefold())}
                 for letter, rows in sorted(groups.items())]
        return 200, {'artists': {'index': index}}
    if endpoint == 'getGenres':
        if empty:
            return 200, {'genres': {'genre': []}}
        genres = {}
        for song in SONGS:
            name = song.get('genre') or 'Other'
            genres.setdefault(name, {'songCount': 0, 'albums': set()})
            genres[name]['songCount'] += 1
            if song.get('albumId'):
                genres[name]['albums'].add(song['albumId'])
        rows = [{'value': name, 'songCount': row['songCount'], 'albumCount': len(row['albums'])}
                for name, row in sorted(genres.items())]
        return 200, {'genres': {'genre': rows}}
    if endpoint == 'getSongsByGenre':
        if empty:
            return 200, {'songList': {'song': []}}
        genre = normalize(field('genre'))
        rows = [starred('song', s) for s in SONGS if normalize(s.get('genre') or '') == genre]
        return 200, {'songList': {'song': rows[:int(field('count', '500') or '500')]}}
    if endpoint == 'getAlbumList2':
        if empty:
            return 200, {'albumList2': {'album': []}}
        kind = field('type', 'alphabeticalByName')
        albums = list(ALBUMS)
        if kind == 'newest':
            albums.sort(key=lambda a: a.get('created') or '', reverse=True)
        elif kind == 'recent':
            recent_order = ['fixture-album-1', 'fixture-album-noor-1', 'fixture-album-kestrel-1',
                            'fixture-album-2', 'fixture-album-3', 'fixture-album-4']
            albums.sort(key=lambda a: recent_order.index(a['id']) if a['id'] in recent_order else 99)
        elif kind == 'alphabeticalByName':
            albums.sort(key=lambda a: a['name'].casefold())
        elif kind == 'alphabeticalByArtist':
            albums.sort(key=lambda a: (a['artist'].casefold(), -int(a.get('year') or 0), a['name'].casefold()))
        elif kind == 'frequent':
            albums.sort(key=lambda a: (-(a.get('playCount') or 0), a['name'].casefold()))
        elif kind == 'byYear':
            albums.sort(key=lambda a: (-int(a.get('year') or 0), a['name'].casefold()))
        elif kind == 'starred':
            albums.sort(key=lambda a: (a['id'] not in STATE['starred']['album'], a['name'].casefold()))
        size = max(1, int(field('size', '500') or '500'))
        offset = max(0, int(field('offset', '0') or '0'))
        return 200, {'albumList2': {'album': [desktop_album_view(a) for a in albums[offset:offset + size]]}}
    if endpoint == 'getPlaylists':
        if empty:
            return 200, {'playlists': {'playlist': []}}
        return 200, {'playlists': {'playlist': [desktop_playlist_view(p) for p in PLAYLISTS.values()]}}
    if endpoint == 'getPlaylist':
        playlist = PLAYLISTS.get(field('id'))
        if empty or not playlist:
            return 404, {'detail': 'Playlist unavailable'}
        return 200, {'playlist': desktop_playlist_view(playlist)}
    if endpoint == 'createPlaylist':
        return desktop_create_playlist(self, params, field)
    if endpoint == 'updatePlaylist':
        return desktop_update_playlist(params, field)
    if endpoint == 'deletePlaylist':
        playlist_id = field('playlistId') or field('id')
        playlist = PLAYLISTS.get(playlist_id)
        if not playlist:
            return 404, {'detail': 'Playlist unavailable'}
        if playlist.get('readonly'):
            return 409, {'detail': 'Label is no longer editable.'}
        leaving = [entry['id'] for entry in playlist.get('entry', [])]
        PLAYLISTS.pop(playlist_id, None)
        removed = desktop_record_orphans(leaving)
        event(f'playlist:delete:{playlist_id}')
        return 200, {'removedIds': removed}
    if endpoint == 'getTopSongs':
        if empty:
            return 200, {'topSongs': {'song': []}}
        artist_name = normalize(field('artist'))
        artist_id = field('id')
        rows = [s for s in SONGS if (artist_name and normalize(s.get('artist')) == artist_name)
                or (artist_id and s.get('artistId') == artist_id)]
        rows.sort(key=lambda s: (-(s.get('playCount') or 0), s['title'].casefold()))
        return 200, {'topSongs': {'song': [starred('song', s) for s in rows[:10]]}}
    if endpoint == 'getSong':
        song = desktop_song(field('id'))
        if not song:
            return 404, {'detail': 'Song not found'}
        return 200, {'song': starred('song', song)}
    if endpoint == 'getRandomSongs':
        if empty:
            return 200, {'randomSongs': {'song': []}}
        size = max(1, int(field('size', '10') or '10'))
        return 200, {'randomSongs': {'song': [starred('song', s) for s in SONGS[:size]]}}
    if endpoint == 'updateSong':
        song_id = field('id') or field('songId')
        song = desktop_song(song_id)
        if not song:
            return 404, {'detail': 'Song not found'}
        for key in ('title', 'artist', 'album', 'genre'):
            if field(key):
                song[key] = field(key)
        for key in ('track', 'year'):
            if field(key).isdigit():
                song[key] = int(field(key))
        return 200, {'ok': True}
    return None


def desktop_playlist_song_ids(value):
    if isinstance(value, str):
        return [value] if value else []
    if not isinstance(value, list) or not all(isinstance(key, str) and key for key in value):
        return None
    return list(dict.fromkeys(value))


def desktop_create_playlist(self, params, field):
    global NEXT
    playlist_id = field('playlistId') or field('id')
    ids = desktop_playlist_song_ids(params.get('songId', []))
    if ids is None or any(desktop_song(key) is None for key in ids):
        return 400, {'detail': 'Invalid songs'}
    if playlist_id:
        playlist = PLAYLISTS.get(playlist_id)
        if not playlist:
            return 404, {'detail': 'Playlist unavailable'}
        before = [entry['id'] for entry in playlist.get('entry', [])]
        if not set(before).issubset(set(ids)):
            return 409, {'detail': 'Label changed. Refresh before moving songs.'}
        playlist['entry'] = [dict(desktop_song(key) or {'id': key, 'title': key}) for key in ids]
        desktop_update_playlist_meta(playlist)
        desktop_clear_trash(ids)
        event(f'playlist:reorder:{playlist_id}')
        return 200, {'playlist': desktop_playlist_view(playlist)}
    playlist_id = f'created-{NEXT}'
    NEXT += 1
    now = desktop_now()
    playlist = {
        'id': playlist_id, 'name': field('name'), 'coverArt': f'pl-{playlist_id}',
        'entry': [dict(desktop_song(key) or {'id': key, 'title': key}) for key in ids],
        'readonly': False, 'created': now, 'changed': now,
    }
    PLAYLISTS[playlist_id] = playlist
    desktop_clear_trash(ids)
    event(f'playlist:create:{playlist_id}')
    return 200, {'playlist': desktop_playlist_view(playlist)}


def desktop_update_playlist(params, field):
    playlist_id = field('playlistId') or field('id')
    playlist = PLAYLISTS.get(playlist_id)
    if not playlist:
        return 404, {'detail': 'Playlist unavailable'}
    if playlist.get('readonly'):
        return 409, {'detail': 'Label is no longer editable.'}
    added_ids = params.get('songIdToAdd', [])
    if any(desktop_song(key) is None for key in added_ids):
        return 400, {'detail': 'Invalid songs'}
    if 'name' in params:
        playlist['name'] = field('name')
    for index in sorted((int(n) for n in params.get('songIndexToRemove', [])), reverse=True):
        if 0 <= index < len(playlist['entry']):
            playlist['entry'].pop(index)
    added = []
    for key in added_ids:
        song = desktop_song(key)
        playlist['entry'].append(dict(song))
        added.append(key)
    desktop_update_playlist_meta(playlist)
    desktop_clear_trash(added)
    event(f'playlist:update:{playlist_id}')
    return 200, {}


def desktop_clear_trash(song_ids):
    for key in song_ids:
        STATE.get('desktopTrash', {}).pop(key, None)


def desktop_record_orphans(leaving):
    homes = desktop_homes()
    sources = set(desktop_sources())
    orphaned = []
    for key in sorted(set(leaving)):
        if key in homes or key in sources:
            continue
        song = desktop_song(key)
        if not song:
            continue
        orphaned.append(key)
        now = int(time.time())
        STATE.setdefault('desktopTrash', {})[key] = {
            'id': key, 'title': song.get('title', ''), 'artist': song.get('artist', ''),
            'removed': now, 'expires': now + 7 * 86400,
        }
        event(f'trash:{key}')
    return orphaned


def desktop_saved_recording(title, artist, duration):
    key = (' '.join(str(artist or '').casefold().split()), ' '.join(str(title or '').casefold().split()))
    if not key[0] or not key[1]:
        return False
    for song_id in desktop_homes():
        song = desktop_song(song_id)
        if not song:
            continue
        other = (' '.join(str(song.get('artist') or '').casefold().split()),
                 ' '.join(str(song.get('title') or '').casefold().split()))
        if other == key:
            length = song.get('duration') or 0
            if not duration or not length or abs(length - duration) <= 2:
                return True
    return False


def desktop_listen_later(host, body, method):
    def parse():
        try:
            return json.loads(body or b'{}')
        except ValueError:
            return None

    if method == 'GET':
        if DESKTOP_CONFIG['empty']:
            return 200, {'streamOnlyIds': [], 'items': [], 'videos': {}}
        snapshot = desktop_snapshot(host, True)
        return 200, snapshot['listenLater']
    data = parse()
    if not isinstance(data, dict):
        return 400, {'detail': 'Choose a song.'}
    song = data.get('song')
    included = data.get('included')
    if (not isinstance(song, dict) or not isinstance(song.get('id'), str)
            or not song['id'] or type(included) is not bool):
        return 400, {'detail': 'Choose a song.'}
    key = song['id']
    homes = desktop_homes()
    sources = set(desktop_sources())
    videos = STATE.get('desktopVideos', {})
    canonical = videos.get(key, key)
    if included:
        if canonical in homes and canonical not in sources:
            return 409, {'detail': 'Song already saved or unavailable.'}
        if canonical in sources:
            STATE['desktopDismissed'] = [item for item in STATE.get('desktopDismissed', []) if item != canonical]
            event(f'listen-later:add:{canonical}')
            return 200, {'ok': True}
        if key in homes:
            return 409, {'detail': 'Song already saved or unavailable.'}
        if not key.startswith('yt:'):
            return 409, {'detail': 'Song already saved or unavailable.'}
        video = key[3:]
        title = song.get('title')
        artist = song.get('artist') or ''
        duration = song.get('duration')
        if (not re.fullmatch(r'[A-Za-z0-9_-]{11}', video) or not isinstance(title, str)
                or not title.strip() or not isinstance(artist, str)
                or not isinstance(duration, (int, float)) or not 0 <= duration <= 86400):
            return 400, {'detail': 'Invalid song.'}
        if desktop_saved_recording(title, artist, duration):
            return 409, {'detail': 'Song already saved.'}
        preview = {'id': key, 'video': video, 'title': title, 'artist': artist, 'duration': duration}
        for field_name in ('album', 'track'):
            if field_name in song:
                preview[field_name] = song[field_name]
        STATE['desktopLater'] = [preview] + [item for item in STATE.get('desktopLater', []) if item['id'] != key]
        event(f'listen-later:add:{key}')
        return 200, {'ok': True}
    if key in sources:
        if key not in STATE.setdefault('desktopDismissed', []):
            STATE['desktopDismissed'].append(key)
        event(f'listen-later:remove:{key}')
        return 200, {'ok': True}
    before = len(STATE.get('desktopLater', []))
    STATE['desktopLater'] = [item for item in STATE.get('desktopLater', [])
                             if item['id'] not in {key, canonical}]
    if len(STATE.get('desktopLater', [])) != before:
        event(f'listen-later:remove:{key}')
    return 200, {'ok': True}


def desktop_attach(body, method):
    try:
        command = json.loads(body or b'{}')
    except ValueError:
        return 400, {'detail': 'Invalid save'}
    if not isinstance(command, dict):
        return 400, {'detail': 'Invalid save'}
    endpoint = command.get('endpoint')
    data = command.get('data')
    if not isinstance(data, dict):
        return 400, {'detail': 'Invalid save'}
    if endpoint == 'star' and set(data) == {'albumId'}:
        album_id = data['albumId']
        album = desktop_album(album_id)
        if not album:
            return 404, {'detail': 'Album unavailable'}
        STATE['starred']['album'][album_id] = desktop_now()
        event(f'star:album:{album_id}')
        return 200, {}
    if endpoint == 'updatePlaylist' and set(data) == {'playlistId', 'songIdToAdd'}:
        playlist = PLAYLISTS.get(data['playlistId'])
        if not playlist:
            return 404, {'detail': 'Playlist unavailable'}
        if playlist.get('readonly'):
            return 409, {'detail': 'Label is no longer editable.'}
        songs = data['songIdToAdd']
        if (not isinstance(songs, list) or not all(isinstance(key, str) and key for key in songs)
                or any(desktop_song(key) is None for key in songs)):
            return 400, {'detail': 'Invalid songs'}
        for key in songs:
            playlist['entry'].append(dict(desktop_song(key)))
        desktop_update_playlist_meta(playlist)
        desktop_clear_trash(songs)
        event(f'playlist:add:{playlist["id"]}')
        return 200, {}
    if endpoint == 'createPlaylist' and set(data) in ({'name', 'songId'}, {'playlistId', 'songId'}):
        ids = desktop_playlist_song_ids(data.get('songId', []))
        if ids is None or any(desktop_song(key) is None for key in ids):
            return 400, {'detail': 'Invalid songs'}
        if 'playlistId' in data:
            playlist_id = data['playlistId']
            playlist = PLAYLISTS.get(playlist_id)
            if not playlist:
                return 409, {'detail': 'Label changed. Refresh before moving songs.'}
            before = [entry['id'] for entry in playlist.get('entry', [])]
            if not set(before).issubset(set(ids)):
                return 409, {'detail': 'Label changed. Refresh before moving songs.'}
            playlist['entry'] = [dict(desktop_song(key) or {'id': key, 'title': key}) for key in ids]
            desktop_update_playlist_meta(playlist)
            desktop_clear_trash(ids)
            event(f'playlist:reorder:{playlist_id}')
            return 200, {'playlist': desktop_playlist_view(playlist)}
        playlist = desktop_make_playlist(data.get('name', ''), ids)
        return 200, {'playlist': desktop_playlist_view(playlist)}
    return 400, {'detail': 'Invalid label edit'}


def desktop_make_playlist(name, ids):
    global NEXT
    playlist_id = f'created-{NEXT}'
    NEXT += 1
    now = desktop_now()
    playlist = {
        'id': playlist_id, 'name': name, 'coverArt': f'pl-{playlist_id}',
        'entry': [dict(desktop_song(key) or {'id': key, 'title': key}) for key in ids],
        'readonly': False, 'created': now, 'changed': now,
    }
    PLAYLISTS[playlist_id] = playlist
    desktop_clear_trash(ids)
    event(f'playlist:create:{playlist_id}')
    return playlist


def desktop_label_edit(body, method):
    try:
        command = json.loads(body or b'{}')
    except ValueError:
        return 400, {'detail': 'Choose songs.'}
    if not isinstance(command, dict):
        return 400, {'detail': 'Choose songs.'}
    if command.get('op') != 'addMissing' or not isinstance(command.get('id'), str) or not command['id']:
        return 400, {'detail': 'Choose a label.'}
    playlist = PLAYLISTS.get(command['id'])
    if not playlist or playlist.get('readonly'):
        return 409, {'detail': 'Label is no longer editable.'}
    jobs = command.get('jobs', [])
    if not isinstance(jobs, list):
        return 400, {'detail': 'Invalid label jobs.'}
    ids = command.get('songIds', [])
    if jobs and ids == []:
        ids = []
    if (not isinstance(ids, list) or not all(isinstance(key, str) and key for key in ids)
            or any(desktop_song(key) is None for key in ids)):
        return 400, {'detail': 'Choose songs.'}
    current = {entry['id'] for entry in playlist.get('entry', [])}
    missing = []
    for key in ids:
        if key not in current and key not in missing:
            missing.append(key)
    for key in missing:
        playlist['entry'].append(dict(desktop_song(key) or {'id': key, 'title': key}))
    if missing:
        desktop_update_playlist_meta(playlist)
        desktop_clear_trash(missing)
        event(f'label:add:{playlist["id"]}')
    for job in jobs:
        video = job.get('videoId') if isinstance(job, dict) else None
        if isinstance(video, str):
            event(f'label-job:{video}:{playlist["id"]}')
    result = {'added': len(missing)}
    if 'jobs' in command:
        result['queued'] = len(jobs)
    return 200, result


def desktop_detach(body, method):
    try:
        command = json.loads(body or b'{}')
    except ValueError:
        return 400, {'detail': 'Choose a label or saved album.'}
    if not isinstance(command, dict):
        return 400, {'detail': 'Choose a label or saved album.'}
    op = command.get('op')
    key = command.get('id')
    if op not in ('delete', 'remove', 'removeSongs', 'unsaveAlbum') or not isinstance(key, str) or not key:
        return 400, {'detail': 'Choose a label or saved album.'}
    if op == 'remove' and not (isinstance(command.get('positions'), list) and isinstance(command.get('expected'), list)):
        return 400, {'detail': 'Choose songs to remove.'}
    if op == 'unsaveAlbum':
        if key not in STATE['starred']['album']:
            return 409, {'detail': 'Album is no longer saved.'}
        leaving = [s['id'] for s in SONGS if s.get('albumId') == key]
        del STATE['starred']['album'][key]
        orphaned = desktop_record_orphans(leaving)
        event(f'unsave:album:{key}')
        return 200, {'removedIds': orphaned}
    playlist = PLAYLISTS.get(key)
    if not playlist or playlist.get('readonly'):
        return 409, {'detail': 'Label is no longer editable.'}
    if op == 'delete':
        leaving = [entry['id'] for entry in playlist.get('entry', [])]
        PLAYLISTS.pop(key, None)
        orphaned = desktop_record_orphans(leaving)
        event(f'label:delete:{key}')
        return 200, {'removedIds': orphaned}
    if op == 'removeSongs':
        song_ids = command.get('songIds')
        if (not isinstance(song_ids, list) or not song_ids
                or not all(isinstance(item, str) and item for item in song_ids)):
            return 400, {'detail': 'Choose songs.'}
        selected = set(song_ids)
        removed = [{'index': index, 'songId': entry['id']}
                   for index, entry in enumerate(playlist.get('entry', [])) if entry['id'] in selected]
        if not removed:
            return 200, {'removed': [], 'removedIds': []}
        positions = {row['index'] for row in removed}
        leaving = {row['songId'] for row in removed}
        playlist['entry'] = [entry for index, entry in enumerate(playlist.get('entry', [])) if index not in positions]
        desktop_update_playlist_meta(playlist)
        orphaned = desktop_record_orphans(leaving)
        event(f'label:remove:{key}')
        return 200, {'removed': removed, 'removedIds': orphaned}
    positions = command.get('positions')
    expected = command.get('expected')
    entries = playlist.get('entry', [])
    if (not positions or len(positions) != len(expected)
            or any(type(index) is not int or index < 0 or index >= len(entries) for index in positions)
            or [entries[index]['id'] for index in positions if 0 <= index < len(entries)] != expected):
        return 409, {'detail': 'Label changed. Refresh before removing songs.'}
    indexes = set(positions)
    leaving = set(expected)
    playlist['entry'] = [entry for index, entry in enumerate(entries) if index not in indexes]
    desktop_update_playlist_meta(playlist)
    orphaned = desktop_record_orphans(leaving)
    event(f'label:remove:{key}')
    return 200, {'removedIds': orphaned}


def desktop_label_membership(body):
    try:
        command = json.loads(body or b'{}')
    except ValueError:
        return 400, {'detail': 'Choose songs.'}
    if not isinstance(command, dict):
        return 400, {'detail': 'Choose songs.'}
    ids = command.get('songIds')
    if not isinstance(ids, list) or not ids or not all(isinstance(key, str) and key for key in ids):
        return 400, {'detail': 'Choose songs.'}
    if DESKTOP_CONFIG['empty']:
        return 200, {'playlists': [], 'savedAlbumIds': []}
    wanted = set(ids)
    rows = []
    for playlist in PLAYLISTS.values():
        label_ids = [entry['id'] for entry in playlist.get('entry', [])]
        matched = sorted(wanted.intersection(label_ids))
        rows.append({
            'id': playlist['id'], 'name': playlist['name'],
            'coverArt': playlist.get('coverArt', f'pl-{playlist["id"]}'),
            'songCount': len(label_ids),
            'duration': sum((desktop_song(key) or {}).get('duration', 0) for key in label_ids),
            'created': playlist.get('created'), 'changed': playlist.get('changed'),
            'readonly': playlist.get('readonly', False), 'contains': len(matched), 'matchedIds': matched,
        })
    return 200, {'playlists': rows, 'savedAlbumIds': sorted(STATE['starred']['album'])}


def desktop_followed(host, body, method, unfollow=False):
    if method == 'GET':
        return 200, {'artists': desktop_followed_view(host)}
    try:
        command = json.loads(body or b'{}')
    except ValueError:
        return 400, {'detail': 'Choose a followed artist.'}
    if not isinstance(command, dict):
        return 400, {'detail': 'Choose a followed artist.'}
    if unfollow:
        artist_id = command.get('id')
        if not isinstance(artist_id, str) or not REMOTE_ARTIST_ID.fullmatch(artist_id):
            return 400, {'detail': 'Choose a followed artist.'}
        STATE['desktopFollowed'] = [row for row in STATE.get('desktopFollowed', []) if row['id'] != artist_id]
        event(f'unfollow:{artist_id}')
        return 200, {'artists': desktop_followed_view(host)}
    artist = command.get('artist') if isinstance(command.get('artist'), dict) else command
    artist_id = artist.get('id')
    name = artist.get('name')
    if (not isinstance(artist_id, str) or not REMOTE_ARTIST_ID.fullmatch(artist_id)
            or not isinstance(name, str) or not name.strip()):
        return 400, {'detail': 'Invalid followed artist.'}
    row = {'id': artist_id, 'name': name.strip()}
    if isinstance(artist.get('artworkUrl'), str) and artist['artworkUrl']:
        row['artworkUrl'] = artist['artworkUrl']
    else:
        model = desktop_remote_model(host)
        browse = artist_id.removeprefix('ytartist:')
        if browse in model['artists']:
            row['artKey'] = model['artists'][browse]['artKey']
    STATE['desktopFollowed'] = [item for item in STATE.get('desktopFollowed', []) if item['id'] != artist_id] + [row]
    event(f'follow:{artist_id}')
    return 200, {'artists': desktop_followed_view(host)}


def desktop_trash(host, body, method):
    if method == 'GET':
        if DESKTOP_CONFIG['empty']:
            return 200, {'songs': []}
        rows = [dict(row) for row in STATE.get('desktopTrash', {}).values()]
        rows.sort(key=lambda row: row.get('removed', 0), reverse=True)
        return 200, {'songs': rows}
    try:
        command = json.loads(body or b'{}')
    except ValueError:
        return 400, {'detail': 'Choose a song.'}
    song_id = command.get('id') if isinstance(command, dict) else None
    if not isinstance(song_id, str) or not song_id:
        return 400, {'detail': 'Choose a song.'}
    row = STATE.get('desktopTrash', {}).get(song_id)
    if not row or row.get('expires', 0) <= time.time():
        return 409, {'detail': 'Song is no longer recoverable.'}
    song = desktop_song(song_id)
    if not song:
        return 409, {'detail': 'Song is no longer recoverable.'}
    if song_id not in desktop_homes():
        target = next((p for p in PLAYLISTS.values() if p.get('name') == 'Unsorted' and not p.get('readonly')), None)
        if target is None:
            target = desktop_make_playlist('Unsorted', [song_id])
        else:
            if not any(entry['id'] == song_id for entry in target['entry']):
                target['entry'].append(dict(song))
                desktop_update_playlist_meta(target)
    STATE['desktopTrash'].pop(song_id, None)
    event(f'restore:{song_id}')
    return 200, {'ok': True}


def desktop_album_orders(body):
    try:
        command = json.loads(body or b'{}')
    except ValueError:
        return 400, {'detail': 'Invalid albums'}
    album_ids = command.get('albumIds') if isinstance(command, dict) else None
    if not isinstance(album_ids, list):
        return 400, {'detail': 'Invalid albums'}
    albums = {}
    for album_id in album_ids:
        if not isinstance(album_id, str):
            continue
        album = desktop_album(album_id)
        if not album:
            continue
        tracks = sorted([s for s in SONGS if s.get('albumId') == album_id],
                        key=lambda s: (s.get('discNumber') or 1, s.get('track') or 0))
        albums[album_id] = {
            'ids': [s['id'] for s in tracks],
            'tracks': {s['id']: s['track'] for s in tracks if (s.get('track') or 0) > 0},
        }
    return 200, {'albums': albums}


def desktop_song_tags(song_id, body):
    song = desktop_song(song_id)
    if not song:
        return 404, {'detail': 'Song file not found'}
    try:
        edits = json.loads(body or b'{}')
    except ValueError:
        return 422, {'detail': 'Send the tag changes as a JSON object'}
    if not isinstance(edits, dict):
        return 422, {'detail': 'Send the tag changes as a JSON object'}
    changed = False
    for key, value in edits.items():
        if key not in ('title', 'artist', 'album', 'track', 'year', 'genre'):
            return 422, {'detail': f'{key} cannot be edited'}
        if key in ('title', 'artist', 'album', 'genre'):
            if value is not None and not isinstance(value, str):
                return 422, {'detail': f'{key} must be text'}
            if key == 'title' and (not isinstance(value, str) or not value.strip()):
                return 422, {'detail': 'title must not be empty'}
            text = (value or '').strip()
            if song.get(key) != text:
                song[key] = text
                changed = True
        else:
            if value in (None, '', 0):
                new_value = None
            elif isinstance(value, int) and not isinstance(value, bool):
                new_value = value
            else:
                return 422, {'detail': f'{key} must be a number'}
            if key == 'track' and new_value is not None and not 1 <= new_value <= 999:
                return 422, {'detail': 'track must be from 1 to 999'}
            if key == 'year' and new_value is not None and not 1000 <= new_value <= 9999:
                return 422, {'detail': 'year must be from 1000 to 9999'}
            if song.get(key) != new_value:
                song[key] = new_value
                changed = True
    if changed:
        desktop_refresh_album_stats()
        event(f'edit-tags:{song_id}')
    return 200, {
        'ok': True, 'id': song_id, 'changed': changed, 'title': song.get('title', ''),
        'artist': song.get('artist', ''), 'album': song.get('album', ''),
        'track': song.get('track'), 'year': song.get('year'), 'genre': song.get('genre', ''),
    }


def desktop_delete_song(song_id):
    global SONGS
    if not desktop_song(song_id):
        return 404, {'detail': 'Song file not found'}
    SONGS = [song for song in SONGS if song['id'] != song_id]
    for playlist in PLAYLISTS.values():
        before = len(playlist.get('entry', []))
        playlist['entry'] = [entry for entry in playlist.get('entry', []) if entry['id'] != song_id]
        if len(playlist['entry']) != before:
            desktop_update_playlist_meta(playlist)
    STATE['starred']['song'].pop(song_id, None)
    STATE['desktopTrash'].pop(song_id, None)
    if song_id in STATE.get('desktopSources', []):
        STATE['desktopSources'] = [key for key in STATE['desktopSources'] if key != song_id]
    desktop_refresh_album_stats()
    event(f'delete-song:{song_id}')
    return 200, {'ok': True}


def desktop_metadata_lookup(host, field):
    if DESKTOP_CONFIG['empty']:
        return 200, {'candidates': []}
    query = field('q') or ' '.join(part for part in (field('artist'), field('title')) if part)
    rows = []
    for song in SONGS:
        if desktop_text_matches(query, song.get('title'), song.get('artist'), song.get('album')):
            rows.append({
                'source': 'fixture', 'title': song.get('title', ''), 'artist': song.get('artist', ''),
                'album': song.get('album', ''), 'year': song.get('year'),
                'artwork': art_base(host) + song.get('coverArt', song['id']),
                'durationSec': float(song.get('duration', 0)), 'explicit': False,
                'isrc': 'FIXTURE' + song['id'].upper(),
            })
    return 200, {'candidates': rows[:5]}


def desktop_control_state(host):
    return {
        'empty': DESKTOP_CONFIG['empty'], 'fail': list(DESKTOP_CONFIG['fail']),
        'hold': list(DESKTOP_CONFIG.get('hold', [])),
        'labels': [{'id': p['id'], 'name': p['name'], 'songIds': [e['id'] for e in p['entry']]}
                   for p in PLAYLISTS.values()],
        'streamOnlyIds': desktop_stream_only(),
        'laterIds': [item['id'] for item in STATE.get('desktopLater', [])],
        'removed': sorted(key for key in STATE.get('desktopTrash', {}) if key not in desktop_homes()),
        'trash': sorted(STATE.get('desktopTrash', {})),
        'followedArtists': [row['id'] for row in STATE.get('desktopFollowed', [])],
        'revision': desktop_snapshot(host, True)['revision'],
    }


def parse_hold(value):
    if isinstance(value, str):
        value = [value] if value else []
    if not isinstance(value, list) or not all(isinstance(item, str) for item in value):
        return None
    return value


def desktop_config(host, body):
    try:
        data = json.loads(body or b'{}') if body else {}
    except ValueError:
        return 400, {'detail': 'Invalid fixture config'}
    if not isinstance(data, dict):
        return 400, {'detail': 'Invalid fixture config'}
    if data.get('reset'):
        reset_management()
        if 'empty' in data:
            DESKTOP_CONFIG['empty'] = bool(data['empty'])
        if 'fail' in data:
            fail = data['fail']
            if not isinstance(fail, list) or not all(isinstance(item, str) for item in fail):
                return 400, {'detail': 'fail must be a list of path fragments'}
            DESKTOP_CONFIG['fail'] = list(fail)
        if 'hold' in data:
            hold = parse_hold(data['hold'])
            if hold is None:
                return 400, {'detail': 'hold must be a list of path fragments'}
            set_hold(hold)
        return 200, {'ok': True, 'desktop': desktop_control_state(host)}
    if 'empty' in data:
        if not isinstance(data['empty'], bool):
            return 400, {'detail': 'empty must be true or false'}
        DESKTOP_CONFIG['empty'] = data['empty']
    if 'fail' in data:
        fail = data['fail']
        if isinstance(fail, str):
            fail = [fail] if fail else []
        if not isinstance(fail, list) or not all(isinstance(item, str) for item in fail):
            return 400, {'detail': 'fail must be a list of path fragments'}
        DESKTOP_CONFIG['fail'] = list(fail)
    if 'hold' in data:
        hold = parse_hold(data['hold'])
        if hold is None:
            return 400, {'detail': 'hold must be a list of path fragments'}
        set_hold(hold)
    return 200, {'ok': True, 'desktop': desktop_control_state(host)}


def desktop_fetch(self, path, field, body, method):
    host = self.headers.get('host', '127.0.0.1')
    if path == '__fixture/config':
        return desktop_config(host, body)
    if path == '__fixture/reset':
        reset_management()
        return 200, {'ok': True, 'desktop': desktop_control_state(host)}
    if path == '__fixture/state':
        return None
    if path == 'library/sync':
        if method != 'GET':
            return None
        listen_later = field('listenLater') in ('true', '1')
        data = desktop_snapshot(host, listen_later)
        revision = field('revision')
        if revision and revision == data['revision']:
            return 200, {'revision': revision, 'unchanged': True}
        return 200, data
    if path == 'library/listen-later':
        return desktop_listen_later(host, body, method)
    if path == 'library/attach' and method == 'POST':
        return desktop_attach(body, method)
    if path == 'library/label' and method == 'POST':
        return desktop_label_edit(body, method)
    if path == 'library/detach' and method == 'POST':
        return desktop_detach(body, method)
    if path == 'library/label-membership' and method == 'POST':
        return desktop_label_membership(body)
    if path == 'library/followed-artists':
        return desktop_followed(host, body, method)
    if path == 'library/followed-artists/unfollow' and method == 'POST':
        return desktop_followed(host, body, method, unfollow=True)
    if path == 'library/trash':
        return desktop_trash(host, body, method)
    if path == 'library/restore' and method == 'POST':
        return desktop_trash(host, body, method)
    if path == 'library/album-orders' and method == 'POST':
        return desktop_album_orders(body)
    if path == 'home':
        if DESKTOP_CONFIG['empty']:
            return 200, {'topSongs': [], 'rediscover': []}
        top_ids = ['fixture-1', 'fixture-song-noor-2', 'fixture-4', 'fixture-song-kestrel-1', 'fixture-song-ines-2']
        rediscover_ids = ['fixture-7', 'fixture-5', 'fixture-song-kestrel-5', 'fixture-song-vesper-1',
                          'fixture-song-noor-4', 'fixture-song-ines-1', 'fixture-3', 'fixture-8']
        pick = lambda ids: [starred('song', s) for key in ids if (s := desktop_song(key))]
        return 200, {'topSongs': pick(top_ids), 'rediscover': pick(rediscover_ids)}
    if path == 'search':
        if field('q') in ('ZayMusic', 'Late ranking', 'huis clos memodemo'):
            return None
        return 200, desktop_search(host, field('q'))
    if path == 'suggest':
        if DESKTOP_CONFIG['empty']:
            return 200, {'suggestions': [], 'correction': None}
        return 200, {'suggestions': desktop_suggestions(host, field('q')), 'correction': None}
    if path == 'artist':
        browse = field('browseId')
        result = desktop_artist_page(host, browse, field('full') == 'true', field('waitForSongs') == 'true')
        if result is not None:
            return 200, result
        return None
    if path == 'album':
        result = desktop_remote_album(host, field('browseId'))
        if result is not None:
            return 200, result
        return None
    if path == 'radio':
        return desktop_radio(host, field)
    if path == 'metadata/lookup':
        return desktop_metadata_lookup(host, field)
    if path.startswith('music/') and path.endswith('/tags') and method == 'POST':
        song_id = unquote(path[len('music/'):-len('/tags')])
        return desktop_song_tags(song_id, body)
    if path.startswith('music/') and method == 'DELETE':
        song_id = unquote(path.removeprefix('music/'))
        return desktop_delete_song(song_id)
    return None


def desktop_radio(host, field):
    if DESKTOP_CONFIG['empty']:
        return 200, {'sources': [], 'candidates': []}
    browse = field('artistBrowseId')
    station = field('stationArtist')
    if browse:
        if browse == 'UC' + 'a' * 22:
            return 200, {'sources': ['ytm-artist-radio'],
                         'candidates': [radio_candidate('fixtureRad1', host)]}
        model = desktop_remote_model(host)
        if browse in model['artist_candidates']:
            return 200, {'sources': ['ytm-artist-radio'], 'candidates': model['artist_candidates'][browse]}
        return 404, {'detail': 'Unknown artist'}
    if station:
        return 200, {'sources': ['ytm-artist-radio'],
                     'candidates': desktop_radio_pool(host, (field('artist'), field('title')))}
    if field('afterVideoId'):
        return 200, {'sources': [], 'candidates': []}
    return 200, {'sources': ['ytm-watch-radio'],
                 'candidates': desktop_radio_pool(host, (field('artist'), field('title')))}


def event(name):
    STATE['events'].append(name)


def parse_byte_range(header, total):
    match = re.fullmatch(r'bytes=(\d*)-(\d*)', header.strip())
    if not match:
        return None
    first, last = match.groups()
    if not first and not last:
        return None
    if not first:
        length = int(last)
        if length <= 0:
            return None
        return max(0, total - length), total - 1
    start = int(first)
    end = int(last) if last else total - 1
    if start >= total or end < start:
        return None
    return start, min(end, total - 1)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        self.handle_request()

    def do_POST(self):
        self.handle_request()

    def do_DELETE(self):
        self.handle_request()

    def send_audio(self, data):
        if not DESKTOP:
            self.send_response(200)
            self.send_header('content-type', 'audio/wav')
            self.send_header('content-length', str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return
        total = len(data)
        etag = f'"fixture-wav-{total}"'
        status, start, end = 200, 0, total - 1
        range_header = self.headers.get('Range')
        if_range = self.headers.get('If-Range')
        if range_header and (not if_range or if_range == etag):
            span = parse_byte_range(range_header, total)
            if span is None:
                self.send_response(416)
                self.send_header('content-range', f'bytes */{total}')
                self.send_header('content-length', '0')
                self.send_header('accept-ranges', 'bytes')
                self.end_headers()
                return
            start, end = span
            status = 206
        body = data[start:end + 1] if status == 206 else data
        self.send_response(status)
        self.send_header('content-type', 'audio/wav')
        self.send_header('content-length', str(len(body)))
        self.send_header('accept-ranges', 'bytes')
        self.send_header('etag', etag)
        if status == 206:
            self.send_header('content-range', f'bytes {start}-{end}/{total}')
        self.end_headers()
        self.wfile.write(body)

    def handle_request(self):
        global NEXT
        url = urlparse(self.path)
        # The same fixture can sit behind the web gateway or serve native /api/fetch clients.
        if not url.path.startswith(('/rest/', '/api/fetch/')) and url.path != '/healthz':
            url = url._replace(path='/api/fetch' + url.path)
        params = parse_qs(url.query)
        body = self.rfile.read(int(self.headers.get('content-length', '0')))
        if self.headers.get('content-type', '').startswith('application/x-www-form-urlencoded'):
            params.update(parse_qs(body.decode(), keep_blank_values=True))
        field = lambda key, default='': params.get(key, [default])[0]
        wait_for_hold(url.path, self.path)
        if DESKTOP and not url.path.startswith('/api/fetch/__fixture'):
            failed = next((pattern for pattern in DESKTOP_CONFIG['fail']
                           if pattern and (pattern in url.path or pattern in self.path)), None)
            if failed:
                encoded = json.dumps({'detail': f'Fixture failure: {failed}'}).encode()
                self.send_response(503)
                self.send_header('content-type', 'application/json')
                self.send_header('content-length', str(len(encoded)))
                self.end_headers()
                self.wfile.write(encoded)
                return
        endpoint = url.path.removeprefix('/rest/').removesuffix('.view')
        if endpoint == 'getCoverArt':
            art_id, art_size = field('id'), int(field('size', '300'))
            image = desktop_cover_png(art_id, art_size) if DESKTOP else cover_png(art_id, art_size)
            self.send_response(200)
            self.send_header('content-type', 'image/png')
            self.send_header('content-length', str(len(image)))
            self.end_headers()
            self.wfile.write(image)
            return
        result = {}
        status = 200
        audio = None
        with LOCK:
            playlist_id = field('playlistId') or field('id')
            if url.path == '/api/fetch/radio' and field('songRadio') == 'true':
                handled = (200, song_radio(field, self.headers.get('host', '127.0.0.1')))
            elif (endpoint == 'stream' and field('id') == 'fixture-1') or url.path.startswith('/api/fetch/preview/fixtureRad'):
                handled = desktop_wav_request(url, endpoint, field) if DESKTOP else silent_wav()
            else:
                handled = self.management(url, endpoint, params, field, body) if MANAGEMENT else None
            audio = handled if isinstance(handled, bytes) else None
            if audio is not None:
                pass
            elif handled is not None:
                status, result = handled
            elif url.path == '/healthz':
                result = {'ok': True}
            elif endpoint == 'ping':
                result = {}
            elif url.path == '/api/fetch/library/label-membership':
                wanted = set(json.loads(body)['songIds'])
                rows = []
                for playlist in PLAYLISTS.values():
                    ids = [entry['id'] for entry in playlist['entry']]
                    matched = sorted(wanted.intersection(ids))
                    summary = {k: v for k, v in playlist.items() if k != 'entry'}
                    rows.append(dict(summary, songCount=len(ids), contains=len(matched), matchedIds=matched))
                result = {'playlists': rows, 'savedAlbumIds': [album['id'] for album in ALBUMS]}
            elif url.path in ('/api/fetch/library/label', '/api/fetch/library/detach'):
                edit = json.loads(body)
                entries = PLAYLISTS[edit['id']]['entry']
                ids = list(dict.fromkeys(edit['songIds']))
                if edit['op'] == 'addMissing':
                    missing = [key for key in ids if not any(row['id'] == key for row in entries)]
                    entries.extend(dict(next(s for s in SONGS if s['id'] == key)) for key in missing)
                    result = {'added': len(missing)}
                    if edit.get('jobs'):
                        result['queued'] = len(edit['jobs'])
                elif edit['op'] == 'removeSongs':
                    removed = [{'index': i, 'songId': row['id']} for i, row in enumerate(entries) if row['id'] in ids]
                    entries[:] = [row for row in entries if row['id'] not in ids]
                    result = {'removed': removed, 'removedIds': []}
                else:
                    status = 400
            elif url.path == '/api/fetch/jobs':
                result = {'jobs': []}
            elif url.path == '/api/fetch/healthz':
                result = {'ok': True}
            elif url.path == '/api/fetch/home':
                result = {'topSongs': SONGS[:5], 'rediscover': SONGS[5:]}
            elif url.path == '/api/fetch/radio' and field('artistBrowseId') == 'UC' + 'a' * 22:
                result = {'sources': ['ytm-artist-radio'],
                          'candidates': [dict(candidate('fixtureRad1', 'Fixture radio song'), channel='Similar artist')]}
            elif url.path in ('/api/fetch/artist', '/api/fetch/album'):
                art = f"http://{self.headers.get('host', '127.0.0.1')}/rest/getCoverArt?size=300&id="
                if url.path.endswith('/artist'):
                    if field('browseId') == 'UCfixture':
                        result = discovery_artist(art, field('full') == 'true')
                        if field('full') == 'true' and field('waitForSongs') != 'true':
                            result['candidates'] = result['candidates'][:5]
                            result['popularPending'] = True
                    else:
                        status, result = 404, {'detail': 'Unknown artist'}
                else:
                    page = discovery_artist(art, True)
                    album = next((a for a in page['albums'] + page['singles'] if a['browseId'] == field('browseId')), None)
                    if album:
                        tracks = album_tracks(art + album['browseId'])
                        if album in page['singles']:
                            tracks = tracks[:1]
                        result = {'album': album, 'candidates': [dict(t, album=album['title']) for t in tracks]}
                    else:
                        status, result = 502, {'detail': 'Could not load this album'}
            elif url.path == '/api/fetch/search' and field('q') == 'huis clos memodemo':
                art = f"http://{self.headers.get('host', '127.0.0.1')}/rest/getCoverArt?size=300&id="
                video = dict(candidate('fixtureHCv1', 'Huis Clos', album=None, art=art + 'video'),
                             source='youtube', channel='MEMODEMO', durationSec=200)
                song = dict(candidate('fixtureHCs2', 'Huis Clos', album='METRO JAMMERS', art=art + 'album'),
                            channel='MEMODEMO', durationSec=200)
                result = {'candidates': [song, video],
                          'searchOrder': [{'type': 'song', 'id': video['videoId']},
                                          {'type': 'song', 'id': song['videoId']}]}
            elif url.path == '/api/fetch/search' and field('q') in ('ZayMusic', 'Late ranking'):
                result = {
                    'candidates': [candidate('fixtureNew1', 'Fixture discovery song')],
                    'albums': [discovery_album('')],
                    'artists': [{'browseId': 'UCfixture', 'name': 'ZayMusic'}],
                    'searchOrder': [{'type': 'artist', 'id': 'UCfixture'},
                                    {'type': 'album', 'id': 'MPREfixture'},
                                    {'type': 'song', 'id': 'fixtureNew1'}],
                }
                if field('q') == 'Late ranking' and not getattr(self.server, 'mixed_ready', False):
                    self.server.mixed_ready = True
                    result = {'candidates': result['candidates'], 'searchOrderPending': True}
            elif endpoint == 'scrobble':
                result = {}
            elif endpoint == 'getStarred2':
                result = {'starred2': {'song': SONGS, 'album': ALBUMS, 'artist': ARTISTS}}
            elif endpoint == 'getAlbumList2':
                result = {'albumList2': {'album': ALBUMS}}
            elif endpoint == 'getAlbum':
                album = next((a for a in ALBUMS if a['id'] == field('id')), None)
                result = {'album': album and dict(album, song=[s for s in SONGS if s['albumId'] == album['id']])}
            elif endpoint == 'getArtist':
                result = {'artist': dict(ARTISTS[0], album=ALBUMS)}
            elif endpoint == 'getTopSongs':
                result = {'topSongs': {'song': [song for song in SONGS if song['artist'] == field('artist')][:10]}}
            elif endpoint == 'search3':
                query = field('query').lower()
                result = {'searchResult3': {'song': [s for s in SONGS if query in s['title'].lower()], 'album': [], 'artist': []}}
            elif url.path == '/api/fetch/youtube/cookies':
                result = {'configured': False}
            elif endpoint == 'getArtists':
                result = {'artists': {'index': [{'name': 'Z', 'artist': ARTISTS}]}}
            elif endpoint == 'getPlaylists':
                result = {'playlists': {'playlist': [dict(p, songCount=len(p['entry'])) for p in PLAYLISTS.values()]}}
            elif endpoint == 'getPlaylist':
                result = {'playlist': PLAYLISTS.get(playlist_id)}
            elif endpoint == 'createPlaylist':
                if not playlist_id:
                    playlist_id = f'created-{NEXT}'
                    NEXT += 1
                    PLAYLISTS[playlist_id] = {'id': playlist_id, 'name': field('name'), 'entry': [], 'readonly': False}
                playlist = PLAYLISTS[playlist_id]
                playlist['entry'] = [dict(next((s for s in SONGS if s['id'] == key), {'id': key, 'title': key})) for key in params.get('songId', [])]
                result = {'playlist': dict(playlist, songCount=len(playlist['entry']))}
            elif endpoint == 'updatePlaylist':
                playlist = PLAYLISTS[playlist_id]
                if 'name' in params:
                    playlist['name'] = field('name')
                for index in sorted((int(n) for n in params.get('songIndexToRemove', [])), reverse=True):
                    playlist['entry'].pop(index)
                playlist['entry'].extend(dict(next(s for s in SONGS if s['id'] == key)) for key in params.get('songIdToAdd', []))
            elif endpoint == 'deletePlaylist':
                PLAYLISTS.pop(playlist_id, None)
            elif url.path == '/api/fetch/youtube/imports':
                result = {'imports': []}
            else:
                status = 404
                result = {'message': 'Fixture endpoint not implemented'}
        if audio is not None:
            self.send_audio(audio)
            return
        if url.path.startswith('/rest/'):
            result = {'subsonic-response': {'status': 'ok', **result}}
        encoded = json.dumps(result).encode()
        self.send_response(status)
        self.send_header('content-type', 'application/json')
        self.send_header('content-length', str(len(encoded)))
        self.end_headers()
        self.wfile.write(encoded)

    def management(self, url, endpoint, params, field, body):
        """Returns (status, result), raw audio bytes, or None to fall through to default fixtures."""
        path = url.path.removeprefix('/api/fetch/') if url.path.startswith('/api/fetch/') else None
        method = self.command
        art = f"http://{self.headers.get('host', '127.0.0.1')}/rest/getCoverArt?size=300&id="
        json_body = lambda: json.loads(body or b'{}') if body else {}
        if DESKTOP and url.path.startswith('/rest/'):
            handled = desktop_rest(self, endpoint, params, field, body)
            if handled is not None:
                return handled
        if DESKTOP and path is not None:
            handled = desktop_fetch(self, path, field, body, method)
            if handled is not None:
                return handled
        if url.path.startswith('/rest/'):
            if endpoint in ('stream', 'download'):
                return desktop_wav_request(url, endpoint, field) if DESKTOP else silent_wav()
            if endpoint in ('star', 'unstar'):
                for kind, key in (('song', 'id'), ('album', 'albumId'), ('artist', 'artistId')):
                    for item in params.get(key, []):
                        if endpoint == 'star':
                            STATE['starred'][kind][item] = f'2026-02-{len(STATE["events"]) % 27 + 1:02d}T00:00:00Z'
                        else:
                            STATE['starred'][kind].pop(item, None)
                        event(f'{endpoint}:{kind}:{item}')
                return 200, {}
            if endpoint == 'getStarred2':
                pick = lambda kind, rows: [starred(kind, r) for key in STATE['starred'][kind] for r in rows if r['id'] == key]
                return 200, {'starred2': {'song': pick('song', SONGS), 'album': pick('album', ALBUMS), 'artist': pick('artist', artists())}}
            if endpoint == 'search3':
                STATE['searches'].append(['library', field('query')])
                query = normalize(field('query'))
                hit = lambda *values: not query or any(query in normalize(v) for v in values)
                return 200, {'searchResult3': {
                    'song': [starred('song', s) for s in SONGS if hit(s['title'], s['artist'], s['album'])],
                    'album': [starred('album', a) for a in ALBUMS if hit(a['name'], a['artist'])],
                    'artist': [starred('artist', a) for a in artists() if hit(a['name'])]}}
            if endpoint == 'getAlbum':
                album = next((a for a in ALBUMS if a['id'] == field('id')), None)
                return (200, {'album': starred('album', album) | {'song': [starred('song', s) for s in SONGS if s['albumId'] == album['id']]}}) if album else (404, {'message': 'Unknown fixture album'})
            if endpoint == 'getArtist':
                artist = next((a for a in artists() if a['id'] == field('id')), None)
                return (200, {'artist': starred('artist', artist) | {'album': [starred('album', a) for a in ALBUMS if a['artistId'] == artist['id']]}}) if artist else (404, {'message': 'Unknown fixture artist'})
            if endpoint == 'getArtists':
                return 200, {'artists': {'index': [{'name': 'F', 'artist': [EXTRA_ARTIST]}, {'name': 'Z', 'artist': ARTISTS}]}}
            if endpoint == 'getGenres':
                return 200, {'genres': {'genre': [{'value': 'Fixture', 'songCount': len(SONGS), 'albumCount': len(ALBUMS)}]}}
            if endpoint == 'getSongsByGenre':
                return 200, {'songList': {'song': SONGS if field('genre') == 'Fixture' else []}}
            return None
        if path is None:
            return None
        if path == '__fixture/state':
            result = {'events': STATE['events'], 'jobs': STATE['jobs'], 'imports': STATE['imports'], 'starred': {k: list(v) for k, v in STATE['starred'].items()},
                      'albumSaves': STATE['albumSaves'], 'cookies': STATE['cookies'], 'oauthPending': STATE['oauthPending'],
                      'searches': STATE['searches'], 'reports': STATE['reports'], 'cookieLines': STATE['cookieLines']}
            if DESKTOP:
                result['desktop'] = desktop_control_state(self.headers.get('host', '127.0.0.1'))
            return 200, result
        if path in ('agent-reports', 'api/agent-reports') and method == 'POST':
            report = json_body()
            report_id = report.get('id') if isinstance(report, dict) else None
            if not isinstance(report_id, str) or not report_id:
                return 400, {'detail': 'Invalid report id'}
            STATE['reports'].append({
                'id': report_id,
                'app': report.get('app'),
                'note': report.get('note'),
                'screen': report.get('screen'),
                'has_screenshot': isinstance(report.get('screenshot'), str) and bool(report.get('screenshot')),
                'ui_state': report.get('ui_state'),
                'recent_errors': report.get('recent_errors'),
                'recent_requests': report.get('recent_requests'),
            })
            event(f'agent-report:{report_id}')
            return 201, {'ok': True, 'id': report_id}
        if path == 'youtube/cookies':
            cookies = STATE['cookies']
            if method == 'POST':
                # The pasted text is only validated, then dropped: never stored, echoed or logged.
                text = json_body().get('cookies')
                valid = isinstance(text, str) and len(text.strip()) >= 16
                lines = len(text.strip().splitlines()) if valid else 0
                del text
                if not valid:
                    return 400, {'detail': 'Paste the contents of a cookies.txt file'}
                cookies.update(configured=True, verified=True, message='Fixture account verified')
                STATE['cookieLines'] = lines
                event('cookies:saved')
            elif method == 'DELETE':
                cookies.update(configured=False, verified=False, message=None)
                event('cookies:deleted')
                return 200, {'ok': True, 'removed': True}
            elif field('verify') in ('true', '1'):
                event('cookies:verified')
            return 200, dict(cookies, oauth=dict(cookies['oauth']))
        if path == 'youtube/oauth/start' and method == 'POST':
            STATE['oauthPending'] = True
            event('oauth:start')
            return 200, {'user_code': 'FIX-CODE', 'verification_url': 'https://example.invalid/device', 'expires_in': 600}
        if path == 'youtube/oauth/poll' and method == 'POST':
            # Stays pending so screenshots can show the device code.
            return (200, {'connected': False, 'pending': True}) if STATE['oauthPending'] else (400, {'detail': 'No Google sign-in in progress. Start again.'})
        if path == 'youtube/oauth' and method == 'DELETE':
            STATE['oauthPending'] = False
            STATE['cookies']['oauth']['connected'] = False
            event('oauth:disconnect')
            return 200, {'ok': True, 'removed': True}
        if path == 'jobs':
            if method == 'GET':
                return 200, {'jobs': STATE['jobs']}
            request = json_body()
            video = request.get('videoId') or ''
            if not VIDEO_ID.fullmatch(video):
                return 400, {'detail': 'invalid YouTube video id'}
            targets = [t for t in request.get('playlistIds') or [] if isinstance(t, str) and PLAYLIST_ID.fullmatch(t)]
            job = {'id': f'fixture-job-{len(STATE["jobs"]) + len(STATE["events"])}', 'videoId': video, 'status': 'queued', 'stage': 'queued',
                   'progress': 0, 'error': None, 'overrides': request.get('overrides'), 'playlistIds': targets}
            STATE['jobs'].insert(0, job)
            event(f'job:{video}:{",".join(targets)}')
            return 200, {'job': job}
        match = re.fullmatch(r'jobs/([^/]+)(?:/(retry|cancel))?', path)
        if match:
            job = next((j for j in STATE['jobs'] if j['id'] == match[1]), None)
            if job is None:
                return 404, {'detail': 'job not found'}
            action = match[2] or ('delete' if method == 'DELETE' else 'get')
            if action == 'retry' and job['status'] in ('failed', 'cancelled'):
                job.update(status='queued', stage='queued', progress=0, error=None)
            elif action == 'cancel':
                job.update(status='cancelled', stage='cancelled')
            elif action == 'delete':
                STATE['jobs'].remove(job)
                event(f'delete:{job["id"]}')
                return 200, {'ok': True}
            if action != 'get':
                event(f'{action}:{job["id"]}')
            return 200, {'job': job}
        if path == 'youtube/imports':
            if method == 'GET':
                return 200, {'imports': STATE['imports']}
            playlist = json_body().get('playlistId')
            if not isinstance(playlist, str) or not PLAYLIST_ID.fullmatch(playlist):
                return 400, {'detail': 'playlistId required'}
            event(f'import:{playlist}')
            existing = next((i for i in STATE['imports'] if i['ytmPlaylistId'] == playlist), None)
            if existing is None:
                existing = recount({'id': f'fixture-import-{playlist}', 'ytmPlaylistId': playlist, 'name': 'Fixture YouTube playlist', 'playlistId': None,
                                    'createdAt': '2026-01-02T00:00:00Z', 'updatedAt': '2026-01-02T00:00:00Z',
                                    'items': [{'videoId': t['videoId'], 'title': t['title'], 'artist': 'ZayMusic', 'position': n, 'status': 'pending', 'error': None}
                                              for n, t in enumerate(playlist_tracks(''))]})
                STATE['imports'].append(existing)
            return 200, {'import': existing}
        match = re.fullmatch(r'youtube/imports/([^/]+)(?:/(pull|sync))?', path)
        if match:
            item = next((i for i in STATE['imports'] if i['id'] == match[1]), None)
            if item is None:
                return 404, {'detail': 'import not found'}
            if method == 'DELETE' and not match[2]:
                STATE['imports'].remove(item)
                event(f'import-delete:{item["id"]}')
                return 200, {'ok': True}
            if match[2] == 'pull':
                # Additive: only adds songs the local copy lacks, never removes any.
                if not any(t['videoId'] == 'fixturePull1' for t in item['items']):
                    item['items'].append({'videoId': 'fixturePull1', 'title': 'Fixture pulled track', 'artist': 'ZayMusic',
                                          'position': len(item['items']), 'status': 'pending', 'error': None})
            elif match[2] == 'sync':
                for track in item['items']:
                    if track['status'] == 'pending':
                        track['status'] = 'done'
            if match[2]:
                event(f'{match[2]}:{item["id"]}')
            return 200, {'import': recount(item)}
        if path == 'youtube/library/playlists':
            return 200, {'playlists': [{'playlistId': 'PLfixture', 'title': 'Fixture YouTube playlist', 'count': 4, 'owned': True,
                                        'thumbnails': [{'url': art + 'yt-PLfixture', 'width': 300, 'height': 300}]}]}
        if path == 'youtube/library/playlists/PLfixture':
            return 200, {'id': 'PLfixture', 'title': 'Fixture YouTube playlist', 'tracks': playlist_tracks(art + 'yt-PLfixture')}
        if path == 'search':
            STATE['searches'].append(['discovery', field('q')])
            if field('q') in ('ZayMusic', 'huis clos memodemo'):
                return None  # Share the mixed result with the Swift bridge fixture.
            query = normalize(field('q'))
            known = any(query in normalize(s['title']) for s in SONGS)
            return 200, {'candidates': [candidate('fixtureNew1', 'Fixture discovery song', art=art + 'yt-new-1'),
                                        candidate('fixtureNew2', 'Fixture discovery live', art=art + 'yt-new-2')],
                         'albums': [discovery_album(art + 'yt-album')],
                         'correction': None if known else {'artist': 'ZayMusic', 'title': 'Fixture song 1'},
                         'suggestions': ['fixture song', 'fixture album']}
        if path == 'suggest':
            return 200, {'suggestions': ['fixture song', 'fixture album'], 'correction': None}
        if path == 'album-saves' and method == 'POST':
            request = json_body()
            STATE['albumSaves'].append({'title': request.get('title'), 'artist': request.get('artist')})
            event(f'album-save:{request.get("title")}')
            return 200, {'albumId': None}
        if path == 'resolve':
            target = field('url')
            if 'list=' in target:
                return 200, {'kind': 'playlist', 'title': 'Fixture YouTube playlist', 'candidates': playlist_tracks(art + 'yt-PLfixture')}
            if '/browse/' in target:
                return 200, {'kind': 'album', 'title': 'Fixture discovery album', 'candidates': album_tracks(art + 'yt-album')}
            video = parse_qs(urlparse(target).query).get('v', ['fixtureUrl1'])[0]
            return 200, {'kind': 'video', 'title': None, 'candidates': [candidate(video if VIDEO_ID.fullmatch(video) else 'fixtureUrl1', 'Fixture linked video', art=art + 'yt-url')]}
        if path.startswith('library/albums/') and path.endswith('/order'):
            album = path.removeprefix('library/albums/').removesuffix('/order')
            return 200, {'tracks': {s['id']: n for n, s in enumerate((s for s in SONGS if s['albumId'] == album), 1)}}
        if path == 'preview/warm':
            return 200, {}
        if path.startswith('preview/'):
            return desktop_wav_request(url, endpoint, field) if DESKTOP else silent_wav()
        if path == 'radio':
            return 200, {'candidates': [], 'sources': []}
        if path.startswith('music/') and method == 'DELETE':
            event(f'delete-song:{path.removeprefix("music/")}')
            return 200, {'ok': True}
        return None


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--port', type=int, default=18765)
    parser.add_argument('--ready-file')
    parser.add_argument('--management-fixtures', action='store_true', help='serve fake settings, jobs, imports and discovery data')
    parser.add_argument('--desktop-fixtures', action='store_true', help='serve the realistic desktop QA catalog (implies --management-fixtures)')
    args = parser.parse_args()
    if args.desktop_fixtures:
        DESKTOP = True
    if args.management_fixtures or args.desktop_fixtures:
        MANAGEMENT = True
        reset_management()
    server = ThreadingHTTPServer(('127.0.0.1', args.port), Handler)
    if args.ready_file:
        Path(args.ready_file).write_text(f'http://127.0.0.1:{server.server_address[1]}')
    server.serve_forever()
