#!/usr/bin/env python3
"""Check existing Navidrome labels and optionally file exactly the expected orphans once."""
import argparse
import json
from urllib.parse import urlencode
from urllib.request import Request, urlopen

BASE = "http://127.0.0.1:3847"


def api(endpoint, write=False, **params):
    path = BASE + "/rest/" + endpoint
    query = urlencode({"f": "json", **params}, doseq=True)
    request = (Request(path, data=query.encode(), headers={"Origin": BASE})
               if write else Request(path + "?" + query))
    with urlopen(request, timeout=30) as response:
        result = json.load(response)["subsonic-response"]
    if result["status"] != "ok":
        raise RuntimeError("Library request failed")
    return result


def inventory():
    songs = {}
    for offset in range(0, 100000, 500):
        page = api("search3", query="", songOffset=offset, songCount=500, albumCount=0, artistCount=0)
        batch = page["searchResult3"].get("song", [])
        for song in batch:
            if song["id"] in songs:
                raise RuntimeError("Library changed during paging")
            songs[song["id"]] = song.get("albumId")
        if len(batch) < 500:
            break
    else:
        raise RuntimeError("Library paging limit reached")
    labels = {}
    filed = set()
    for label in api("getPlaylists")["playlists"].get("playlist", []):
        entries = api("getPlaylist", id=label["id"])["playlist"].get("entry", [])
        order = [row["id"] for row in entries]
        if len(order) != label["songCount"]:
            raise RuntimeError("Label changed during migration")
        labels[label["id"]] = (label["name"], order)
        filed.update(order)
    albums = {row["id"] for row in api("getStarred2")["starred2"].get("album", [])}
    unfiled = [key for key, album in songs.items() if key not in filed and album not in albums]
    print(f"{len(songs)} songs, {len(labels)} labels, {len(albums)} saved albums, {len(unfiled)} unfiled")
    return songs, labels, unfiled


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--apply-count", type=int, help="Create Unsorted only for this exact positive count")
    expected = parser.parse_args().apply_count
    songs, labels, unfiled = inventory()
    if expected is None or not unfiled:
        return
    if len(unfiled) != expected or any(name.casefold() == "unsorted" for name, _ in labels.values()):
        raise SystemExit("Unexpected inventory. No changes made.")
    identifier = api("createPlaylist", write=True, name="Unsorted", songId=unfiled)["playlist"]["id"]
    current, after, remaining = inventory()
    if (remaining or current != songs or after.get(identifier) != ("Unsorted", unfiled)
            or any(after.get(key) != value for key, value in labels.items())):
        raise SystemExit("Unexpected result. Check library against backup.")
    print("Every original membership and position verified. Unsorted contains the exact missing songs.")


if __name__ == "__main__":
    main()
