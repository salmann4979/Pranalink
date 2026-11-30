"""Pre-fills hospital map locations from OpenStreetMap (Nominatim). Needs internet.

Run in the backend folder (venv active):   python geocode_hospitals.py
Takes about 2-3 minutes (the service allows 1 request per second).

Results are saved as NOT VERIFIED, because name searches can land on the wrong place.
Open http://localhost:8001/admin -> Hospital locations, check each one on the map,
fix the wrong ones, and press Save (that marks it verified). Already verified
hospitals are never overwritten. Review copy: hospital_locations_review.csv
"""
import csv
import json
import time
import urllib.parse
import urllib.request
from contextlib import closing

import main

HEADERS = {"User-Agent": "PranaLink-student-project/1.0"}


def lookup(q):
    url = "https://nominatim.openstreetmap.org/search?" + urllib.parse.urlencode({
        "q": q, "format": "json", "limit": 1, "countrycodes": "in",
        "viewbox": "74.5,13.0,77.6,8.0", "bounded": 1,  # Kerala only
    })
    try:
        with urllib.request.urlopen(urllib.request.Request(url, headers=HEADERS), timeout=20) as r:
            data = json.load(r)
    except Exception as e:
        print("   request failed:", e)
        return None
    finally:
        time.sleep(1.2)
    return (float(data[0]["lat"]), float(data[0]["lon"]), data[0].get("display_name", "")) if data else None


main.init_db()
rows, missing = [], []
with closing(main.db()) as c:
    verified = {r["label"] for r in c.execute("SELECT label FROM hospital_locations WHERE verified=1").fetchall()}
    for i, h in enumerate(main.HOSPITALS, 1):
        if h["label"] in verified:
            continue
        print(f"[{i}/{len(main.HOSPITALS)}] {h['label']}")
        res = lookup(f"{h['name']}, {h['place']}, {h['district']}, Kerala") or lookup(f"{h['name']} {h['district']} Kerala")
        if not res:
            missing.append(h["label"])
            continue
        c.execute(
            "INSERT INTO hospital_locations(label, lat, lng, updated, verified) VALUES (?,?,?,?,0) "
            "ON CONFLICT(label) DO UPDATE SET lat=excluded.lat, lng=excluded.lng, updated=excluded.updated, verified=0",
            (h["label"], res[0], res[1], time.time()),
        )
        c.commit()
        rows.append((h["label"], h["district"], res[0], res[1], res[2]))

with open("hospital_locations_review.csv", "w", newline="") as f:
    w = csv.writer(f)
    w.writerow(["hospital", "district", "lat", "lng", "found_place"])
    w.writerows(rows)
print(f"\nSaved {len(rows)} locations (not verified yet). Not found: {len(missing)}")
for m in missing:
    print("  -", m)
print("Now open http://localhost:8001/admin and check them.")
