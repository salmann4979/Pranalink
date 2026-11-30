"""PranaLink - backend (FastAPI + SQLite) with login and role-based access.

Run:  uvicorn main:app --reload --port 8000
Docs: http://127.0.0.1:8000/docs
If you used an older version, delete ambulance.db first (the schema changed).
"""
import asyncio
import base64
import hashlib
import hmac
import json
import math
import os
import random
import re
import sqlite3
import time
from contextlib import asynccontextmanager, closing
from pathlib import Path
from typing import Optional

from fastapi import Depends, FastAPI, Header, HTTPException
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse
from pydantic import BaseModel, Field

DB_PATH = os.getenv("DB_PATH", "ambulance.db")
API_KEY = os.getenv("DEVICE_API_KEY", "dev-key")  # ESP32 sends this in X-API-Key
SECRET = os.getenv("SECRET_KEY", "change-me-in-production").encode()  # signs login tokens
TOKEN_TTL = 12 * 3600
DEMO_PIN = os.getenv("AMBULANCE_DEMO_PIN", "1234")  # for AMB-101
DEMO_HOSPITAL_PASSWORD = os.getenv("HOSPITAL_DEMO_PASSWORD", "hospital123")  # only used when users are first seeded
DEMO_SPEED_KMH = float(os.getenv("DEMO_SPEED_KMH", "50"))  # speed of the simulated ambulance
ADMIN_PASSWORD = os.getenv("ADMIN_PASSWORD", "admin123")  # CHANGE: export ADMIN_PASSWORD=... before starting
HOSPITALS = json.loads((Path(__file__).parent / "hospitals.json").read_text())
LABELS = {h["label"] for h in HOSPITALS}

# hr, spo2, temp, systolic, diastolic
TARGETS = {
    "stable": (74, 98, 36.8, 120, 80),
    "attention": (118, 92, 38.3, 152, 96),
    "critical": (144, 85, 39.2, 78, 50),
}


# Approximate district centres. Used ONLY when a hospital has not saved its exact location.
DISTRICT_CENTER = {
    "Thiruvananthapuram": (8.5241, 76.9366), "Kollam": (8.8932, 76.6141),
    "Pathanamthitta": (9.2648, 76.7870), "Alappuzha": (9.4981, 76.3388),
    "Kottayam": (9.5916, 76.5222), "Idukki": (9.8494, 76.9710),
    "Ernakulam": (9.9312, 76.2673), "Thrissur": (10.5276, 76.2144),
    "Palakkad": (10.7867, 76.6548), "Malappuram": (11.0510, 76.0711),
    "Kozhikode": (11.2588, 75.7804), "Wayanad": (11.6103, 76.0830),
    "Kannur": (11.8745, 75.3704), "Kasaragod": (12.4996, 74.9869),
}


def km_between(lat1, lng1, lat2, lng2) -> float:
    p1, p2 = math.radians(lat1), math.radians(lat2)
    a = math.sin((p2 - p1) / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(math.radians(lng2 - lng1) / 2) ** 2
    return 6371.0 * 2 * math.asin(math.sqrt(a))


def hospital_point(c, label: str):
    """Checked position if available, else a searched (unchecked) one, else the district centre."""
    r = c.execute("SELECT lat, lng, verified FROM hospital_locations WHERE label=?", (label,)).fetchone()
    if r:  # exact=False means "found by search, not checked by a person yet"
        return {"lat": r["lat"], "lng": r["lng"], "exact": bool(r["verified"])}
    h = next((x for x in HOSPITALS if x["label"] == label), None)
    if h and h["district"] in DISTRICT_CENTER:
        lat, lng = DISTRICT_CENTER[h["district"]]
        return {"lat": lat, "lng": lng, "exact": False}
    return None


def move_demo_ambulance(c, t):
    """Demo Mode: drives a fake ambulance in a straight line to the hospital.
    Stops as soon as real GPS from the driver's phone arrives."""
    now = time.time()
    last = c.execute("SELECT * FROM locations WHERE trip_id=? ORDER BY id DESC LIMIT 1", (t["id"],)).fetchone()
    if last and last["source"] == "gps" and now - last["ts"] < 20:
        return
    hp = hospital_point(c, t["hospital"])
    if not hp:
        return
    if last:
        lat, lng = last["lat"], last["lng"]
    else:  # start about 6 km away, in a direction that depends on the trip number
        b = math.radians((t["id"] * 47) % 360)
        lat = hp["lat"] + 6.0 * math.cos(b) / 111.0
        lng = hp["lng"] + 6.0 * math.sin(b) / (111.0 * math.cos(math.radians(hp["lat"])))
    d = km_between(lat, lng, hp["lat"], hp["lng"])
    if d < 0.05:
        if not c.execute("SELECT 1 FROM events WHERE trip_id=? AND text='Ambulance arrived at hospital'", (t["id"],)).fetchone():
            add_event(c, t["id"], "Ambulance arrived at hospital")
        if last:
            return
    step = DEMO_SPEED_KMH / 3600.0
    f = 1.0 if d <= step else step / d
    c.execute(
        "INSERT INTO locations(trip_id, ts, lat, lng, speed, source) VALUES (?,?,?,?,?,'sim')",
        (t["id"], now, lat + (hp["lat"] - lat) * f, lng + (hp["lng"] - lng) * f, DEMO_SPEED_KMH),
    )


def classify(hr, spo2, temp, sbp) -> str:
    if spo2 < 90 or hr > 130 or hr < 45 or sbp < 85:
        return "Critical"
    if spo2 < 94 or hr > 110 or hr < 55 or temp >= 38 or sbp > 160:
        return "Attention"
    return "Stable"


def db() -> sqlite3.Connection:
    c = sqlite3.connect(DB_PATH)
    c.row_factory = sqlite3.Row
    return c


def init_db():
    with closing(db()) as c:
        c.executescript(
            """
            CREATE TABLE IF NOT EXISTS trips(
              id INTEGER PRIMARY KEY AUTOINCREMENT, patient_name TEXT, age INTEGER,
              complaint TEXT, hospital TEXT, ambulance_id TEXT, sim_condition TEXT,
              status TEXT DEFAULT 'Stable', eta_seconds INTEGER DEFAULT 720,
              ready INTEGER DEFAULT 0, active INTEGER DEFAULT 1, created REAL);
            CREATE TABLE IF NOT EXISTS vitals(
              id INTEGER PRIMARY KEY AUTOINCREMENT, trip_id INTEGER, ts REAL,
              hr REAL, spo2 REAL, temp REAL, sbp REAL, dbp REAL, status TEXT);
            CREATE TABLE IF NOT EXISTS events(
              id INTEGER PRIMARY KEY AUTOINCREMENT, trip_id INTEGER, ts REAL, text TEXT);
            CREATE TABLE IF NOT EXISTS users(
              id INTEGER PRIMARY KEY AUTOINCREMENT, username TEXT, role TEXT,
              hospital TEXT, salt TEXT, pw_hash TEXT, UNIQUE(username, role));
            CREATE TABLE IF NOT EXISTS drivers(
              id INTEGER PRIMARY KEY AUTOINCREMENT, vehicle_no TEXT UNIQUE NOT NULL,
              driver_name TEXT NOT NULL, phone TEXT NOT NULL, salt TEXT NOT NULL,
              pw_hash TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending', created REAL);
            CREATE TABLE IF NOT EXISTS locations(
              id INTEGER PRIMARY KEY AUTOINCREMENT, trip_id INTEGER, ts REAL,
              lat REAL, lng REAL, speed REAL, source TEXT);
            CREATE TABLE IF NOT EXISTS hospital_locations(
              label TEXT PRIMARY KEY, lat REAL, lng REAL, updated REAL, verified INTEGER DEFAULT 1);
            CREATE INDEX IF NOT EXISTS ix_loc ON locations(trip_id, id);
            CREATE INDEX IF NOT EXISTS ix_vitals ON vitals(trip_id, id);
            """
        )
        cols = {r[1] for r in c.execute("PRAGMA table_info(hospital_locations)").fetchall()}
        if "verified" not in cols:  # database made before this version
            c.execute("ALTER TABLE hospital_locations ADD COLUMN verified INTEGER DEFAULT 1")
        if c.execute("SELECT COUNT(*) FROM users").fetchone()[0] == 0:
            seed_users(c)
        c.commit()


# ---------- auth (stdlib only: PBKDF2 passwords + HMAC-signed tokens) ----------
def hash_pw(password: str, salt: bytes) -> str:
    return hashlib.pbkdf2_hmac("sha256", password.encode(), salt, 120_000).hex()


def add_user(c, username, role, hospital, password):
    salt = os.urandom(16)
    c.execute(
        "INSERT INTO users(username, role, hospital, salt, pw_hash) VALUES (?,?,?,?,?)",
        (username, role, hospital, salt.hex(), hash_pw(password, salt)),
    )


def seed_users(c):
    """Demo accounts. Replace with real ones (and real passwords) before going live."""
    for h in HOSPITALS:
        add_user(c, h["label"], "hospital", h["label"], DEMO_HOSPITAL_PASSWORD)


def make_token(u) -> str:
    payload = {"u": u["username"], "r": u["role"], "h": u["hospital"], "exp": int(time.time()) + TOKEN_TTL}
    body = base64.urlsafe_b64encode(json.dumps(payload).encode()).decode().rstrip("=")
    sig = hmac.new(SECRET, body.encode(), hashlib.sha256).hexdigest()
    return f"{body}.{sig}"


def parse_token(token: str) -> dict:
    body, _, sig = token.partition(".")
    good = hmac.new(SECRET, body.encode(), hashlib.sha256).hexdigest()
    if not hmac.compare_digest(sig, good):
        raise ValueError("bad signature")
    payload = json.loads(base64.urlsafe_b64decode(body + "=" * (-len(body) % 4)))
    if payload["exp"] < time.time():
        raise ValueError("expired")
    return payload


def current_user(authorization: str = Header(default="")) -> dict:
    if not authorization.startswith("Bearer "):
        raise HTTPException(401, "Login required")
    try:
        return parse_token(authorization[7:])
    except Exception:
        raise HTTPException(401, "Invalid or expired token")


FAILS: dict = {}  # login throttle: key -> (failures, locked_until)


def add_event(c, trip_id: int, text: str):
    c.execute("INSERT INTO events(trip_id, ts, text) VALUES (?,?,?)", (trip_id, time.time(), text))


def record_vitals(c, trip_id: int, hr, spo2, temp, sbp, dbp):
    status = classify(hr, spo2, temp, sbp)
    c.execute(
        "INSERT INTO vitals(trip_id, ts, hr, spo2, temp, sbp, dbp, status) VALUES (?,?,?,?,?,?,?,?)",
        (trip_id, time.time(), hr, spo2, temp, sbp, dbp, status),
    )
    prev = c.execute("SELECT status FROM trips WHERE id=?", (trip_id,)).fetchone()["status"]
    if prev != status:
        c.execute("UPDATE trips SET status=? WHERE id=?", (status, trip_id))
        add_event(c, trip_id, f"Status changed to {status}")
    return status


def latest(c, trip_id: int):
    r = c.execute("SELECT * FROM vitals WHERE trip_id=? ORDER BY id DESC LIMIT 1", (trip_id,)).fetchone()
    return dict(r) if r else None


async def simulator():
    """Demo Mode: drives vitals for trips that have a sim_condition."""
    while True:
        await asyncio.sleep(1)
        try:
            with closing(db()) as c:
                for t in c.execute("SELECT * FROM trips WHERE active=1").fetchall():
                    if t["eta_seconds"] > 0:
                        c.execute("UPDATE trips SET eta_seconds=eta_seconds-1 WHERE id=?", (t["id"],))
                    if t["sim_condition"] not in TARGETS:
                        continue
                    last = latest(c, t["id"])
                    cur = (last["hr"], last["spo2"], last["temp"], last["sbp"], last["dbp"]) if last else TARGETS["stable"]
                    tg = TARGETS[t["sim_condition"]]
                    noise = (3, 0.6, 0.1, 3, 3)
                    hr, sp, tp, sb, db_ = (
                        a + (b - a) * 0.18 + (random.random() - 0.5) * n
                        for a, b, n in zip(cur, tg, noise)
                    )
                    record_vitals(c, t["id"], hr, min(100.0, sp), tp, sb, db_)
                    move_demo_ambulance(c, t)
                c.commit()
        except Exception as e:  # keep the loop alive
            print("simulator error:", e)


@asynccontextmanager
async def lifespan(_: FastAPI):
    init_db()
    if ADMIN_PASSWORD == "admin123":
        print("WARNING: admin password is the default. Set ADMIN_PASSWORD before real use.")
    task = asyncio.create_task(simulator())
    yield
    task.cancel()


app = FastAPI(title="PranaLink API", lifespan=lifespan)
app.add_middleware(
    CORSMiddleware,
    allow_origins=os.getenv("CORS_ORIGINS", "*").split(","),
    allow_methods=["*"],
    allow_headers=["*"],
)


class LoginIn(BaseModel):
    role: str  # "paramedic" | "hospital"
    username: str  # ambulance ID, or the hospital label from GET /hospitals
    password: str


class TripIn(BaseModel):
    patient_name: str = Field(min_length=1, max_length=80)
    age: int = Field(ge=0, le=120)
    complaint: str = Field(default="", max_length=200)
    hospital: str
    sim_condition: Optional[str] = "stable"  # "stable" | "attention" | "critical" | null for real device


class VitalsIn(BaseModel):
    hr: float = Field(ge=0, le=300)
    spo2: float = Field(ge=0, le=100)
    temp: float = Field(ge=25, le=45)
    sbp: float = Field(ge=0, le=300)
    dbp: float = Field(ge=0, le=200)


class SimIn(BaseModel):
    condition: str


def trip_dict(c, t) -> dict:
    d = dict(t)
    d["ready"] = bool(d["ready"])
    d["active"] = bool(d["active"])
    d["latest"] = latest(c, d["id"])
    ev = c.execute("SELECT ts, text FROM events WHERE trip_id=? ORDER BY id DESC LIMIT 30", (d["id"],)).fetchall()
    d["events"] = [dict(e) for e in ev]
    loc = c.execute(
        "SELECT lat, lng, ts, speed, source FROM locations WHERE trip_id=? ORDER BY id DESC LIMIT 1", (d["id"],)
    ).fetchone()
    hp = hospital_point(c, d["hospital"])
    d["location"] = dict(loc) if loc else None
    d["hospital_location"] = hp
    d["distance_km"] = None
    if loc and hp:  # live ETA from straight-line distance (a rough estimate, not road routing)
        dist = km_between(loc["lat"], loc["lng"], hp["lat"], hp["lng"])
        d["distance_km"] = round(dist, 2)
        v = loc["speed"] if loc["speed"] and loc["speed"] > 10 else 40
        d["eta_seconds"] = int(dist / v * 3600)
    return d


def get_trip(c, trip_id: int):
    t = c.execute("SELECT * FROM trips WHERE id=?", (trip_id,)).fetchone()
    if not t:
        raise HTTPException(404, "Trip not found")
    return t


def own_trip(c, trip_id: int, user: dict, role: Optional[str] = None):
    """Trip the logged-in user is allowed to see (and act on, if role is given)."""
    t = get_trip(c, trip_id)
    mine = (user["r"] == "paramedic" and t["ambulance_id"] == user["u"]) or (
        user["r"] == "hospital" and t["hospital"] == user["h"]
    )
    if not mine or (role and user["r"] != role):
        raise HTTPException(403, "Not allowed")
    return t


def norm_vehicle(v: str) -> str:
    """'kl 01-ab 1234' -> 'KL01AB1234'"""
    return re.sub(r"[^A-Z0-9]", "", v.upper())


@app.post("/auth/login")
def login(body: LoginIn):
    """role: paramedic (vehicle number + password), hospital (hospital label + password), admin."""
    if body.role not in ("paramedic", "hospital", "admin"):
        raise HTTPException(400, "role must be paramedic, hospital or admin")
    username = body.username.strip()
    if body.role == "paramedic":
        username = norm_vehicle(username)
    elif body.role == "admin":
        username = "admin"
    key = f"{body.role}:{username}"
    fails, until = FAILS.get(key, (0, 0))
    if until > time.time():
        raise HTTPException(429, "Too many attempts. Try again in a minute.")
    row = None
    if body.role == "admin":
        ok = hmac.compare_digest(body.password.encode(), ADMIN_PASSWORD.encode())
    else:
        with closing(db()) as c:
            if body.role == "paramedic":
                row = c.execute("SELECT * FROM drivers WHERE vehicle_no=?", (username,)).fetchone()
            else:
                row = c.execute("SELECT * FROM users WHERE username=? AND role='hospital'", (username,)).fetchone()
        ok = bool(row) and hmac.compare_digest(hash_pw(body.password, bytes.fromhex(row["salt"])), row["pw_hash"])
    if not ok:
        fails += 1
        FAILS[key] = (fails, time.time() + 60 if fails >= 5 else 0)
        raise HTTPException(401, "Wrong credentials")
    FAILS.pop(key, None)
    if body.role == "paramedic":  # told only AFTER the password is right
        if row["status"] == "pending":
            raise HTTPException(403, "Waiting for admin approval")
        if row["status"] != "approved":
            raise HTTPException(403, "This account is not allowed. Contact the admin.")
    user = {
        "username": username,
        "role": body.role,
        "hospital": row["hospital"] if body.role == "hospital" else None,
    }
    out = {"token": make_token(user), **user}
    if body.role == "paramedic":
        out["name"] = row["driver_name"]
    return out


class RegisterIn(BaseModel):
    driver_name: str = Field(min_length=2, max_length=60)
    phone: str = Field(min_length=7, max_length=20)
    vehicle_no: str = Field(min_length=6, max_length=20)  # e.g. KL-01-AB-1234
    password: str = Field(min_length=6, max_length=100)


@app.post("/drivers/register", status_code=201)
def register_driver(body: RegisterIn):
    """Driver signs up. Cannot log in until an admin approves."""
    v = norm_vehicle(body.vehicle_no)
    if not re.fullmatch(r"[A-Z]{2}\d{1,2}[A-Z]{0,3}\d{4}", v):
        raise HTTPException(400, "Vehicle number looks wrong. Example: KL-01-AB-1234")
    phone = re.sub(r"[^0-9+]", "", body.phone)
    if len(phone) < 10:
        raise HTTPException(400, "Enter a valid phone number")
    salt = os.urandom(16)
    try:
        with closing(db()) as c:
            c.execute(
                "INSERT INTO drivers(vehicle_no, driver_name, phone, salt, pw_hash, status, created) "
                "VALUES (?,?,?,?,?,'pending',?)",
                (v, body.driver_name.strip(), phone, salt.hex(), hash_pw(body.password, salt), time.time()),
            )
            c.commit()
    except sqlite3.IntegrityError:
        raise HTTPException(409, "This vehicle is already registered")
    return {"status": "pending", "vehicle_no": v}


# ---------- admin ----------
def admin_only(user: dict = Depends(current_user)) -> dict:
    if user["r"] != "admin":
        raise HTTPException(403, "Admin only")
    return user


@app.get("/admin", include_in_schema=False)
def admin_page():
    return FileResponse(Path(__file__).parent / "admin.html")


@app.get("/admin/drivers")
def admin_drivers(status: Optional[str] = None, user: dict = Depends(admin_only)):
    sql, args = "SELECT id, vehicle_no, driver_name, phone, status, created FROM drivers", []
    if status:
        sql += " WHERE status=?"
        args.append(status)
    with closing(db()) as c:
        return [dict(r) for r in c.execute(sql + " ORDER BY id DESC", args).fetchall()]


@app.post("/admin/drivers/{driver_id}/{action}")
def admin_set_driver(driver_id: int, action: str, user: dict = Depends(admin_only)):
    new = {"approve": "approved", "reject": "rejected", "block": "blocked"}.get(action)
    if not new:
        raise HTTPException(400, "action must be approve, reject or block")
    with closing(db()) as c:
        n = c.execute("UPDATE drivers SET status=? WHERE id=?", (new, driver_id)).rowcount
        c.commit()
    if not n:
        raise HTTPException(404, "Driver not found")
    return {"ok": True, "status": new}


@app.get("/me")
def me(user: dict = Depends(current_user)):
    return user


@app.get("/health")
def health():
    return {"ok": True}


@app.get("/hospitals")
def hospitals(q: str = "", district: Optional[str] = None, kind: Optional[str] = None):
    """kind: 'government' | 'private'"""
    out = []
    for h in HOSPITALS:
        if district and h["district"] != district:
            continue
        if kind == "government" and not h["gov"]:
            continue
        if kind == "private" and h["gov"]:
            continue
        if q and q.lower() not in f"{h['name']} {h['place']} {h['district']}".lower():
            continue
        out.append(h)
    return out


@app.get("/districts")
def districts():
    return sorted({h["district"] for h in HOSPITALS})


@app.post("/trips", status_code=201)
def create_trip(body: TripIn, user: dict = Depends(current_user)):
    if user["r"] != "paramedic":
        raise HTTPException(403, "Only paramedics can send alerts")
    with closing(db()) as c:  # blocked drivers cannot send new alerts, even with an old token
        d = c.execute("SELECT status FROM drivers WHERE vehicle_no=?", (user["u"],)).fetchone()
    if not d or d["status"] != "approved":
        raise HTTPException(403, "Driver account is not approved")
    if body.hospital not in LABELS:
        raise HTTPException(400, "Unknown hospital")
    sim = body.sim_condition if body.sim_condition in TARGETS else None
    with closing(db()) as c:
        cur = c.execute(
            "INSERT INTO trips(patient_name, age, complaint, hospital, ambulance_id, sim_condition, created)"
            " VALUES (?,?,?,?,?,?,?)",
            (body.patient_name, body.age, body.complaint, body.hospital, user["u"], sim, time.time()),
        )
        tid = cur.lastrowid
        add_event(c, tid, "Alert received from ambulance")
        if sim:
            record_vitals(c, tid, *TARGETS["stable"])
        c.commit()
        return trip_dict(c, get_trip(c, tid))


@app.get("/trips")
def list_trips(active: bool = True, user: dict = Depends(current_user)):
    """Paramedics get their own ambulance's trips; hospitals get trips sent to them."""
    sql, args = "SELECT * FROM trips WHERE active=?", [1 if active else 0]
    if user["r"] == "paramedic":
        sql += " AND ambulance_id=?"
        args.append(user["u"])
    else:
        sql += " AND hospital=?"
        args.append(user["h"])
    sql += " ORDER BY id DESC"
    with closing(db()) as c:
        return [trip_dict(c, t) for t in c.execute(sql, args).fetchall()]


@app.get("/trips/{trip_id}")
def read_trip(trip_id: int, user: dict = Depends(current_user)):
    with closing(db()) as c:
        return trip_dict(c, own_trip(c, trip_id, user))


@app.get("/trips/{trip_id}/vitals")
def trip_vitals(trip_id: int, limit: int = 60, user: dict = Depends(current_user)):
    with closing(db()) as c:
        own_trip(c, trip_id, user)
        rows = c.execute(
            "SELECT * FROM vitals WHERE trip_id=? ORDER BY id DESC LIMIT ?", (trip_id, min(limit, 500))
        ).fetchall()
    return [dict(r) for r in reversed(rows)]


@app.post("/trips/{trip_id}/vitals", status_code=201)
def ingest_vitals(trip_id: int, body: VitalsIn, x_api_key: str = Header(default="")):
    """Called by the ESP32 / Raspberry Pi in the ambulance."""
    if x_api_key != API_KEY:
        raise HTTPException(401, "Bad API key")
    with closing(db()) as c:
        get_trip(c, trip_id)
        status = record_vitals(c, trip_id, body.hr, body.spo2, body.temp, body.sbp, body.dbp)
        c.commit()
    return {"status": status}


@app.post("/trips/{trip_id}/simulate")
def set_simulation(trip_id: int, body: SimIn, user: dict = Depends(current_user)):
    if body.condition not in TARGETS:
        raise HTTPException(400, "condition must be stable, attention or critical")
    with closing(db()) as c:
        own_trip(c, trip_id, user, "paramedic")
        c.execute("UPDATE trips SET sim_condition=? WHERE id=?", (body.condition, trip_id))
        c.commit()
    return {"ok": True}


class LocIn(BaseModel):
    lat: float = Field(ge=-90, le=90)
    lng: float = Field(ge=-180, le=180)
    speed: Optional[float] = Field(default=None, ge=0, le=300)  # km/h


@app.post("/trips/{trip_id}/location", status_code=201)
def post_location(trip_id: int, body: LocIn, user: dict = Depends(current_user)):
    """The driver's phone sends its GPS position here every few seconds."""
    with closing(db()) as c:
        t = own_trip(c, trip_id, user, "paramedic")
        if not t["active"]:
            raise HTTPException(409, "Trip is completed")
        c.execute(
            "INSERT INTO locations(trip_id, ts, lat, lng, speed, source) VALUES (?,?,?,?,?,'gps')",
            (trip_id, time.time(), body.lat, body.lng, body.speed),
        )
        c.commit()
    return {"ok": True}


@app.get("/trips/{trip_id}/track")
def trip_track(trip_id: int, limit: int = 300, user: dict = Depends(current_user)):
    with closing(db()) as c:
        own_trip(c, trip_id, user)
        rows = c.execute(
            "SELECT lat, lng, ts FROM locations WHERE trip_id=? ORDER BY id DESC LIMIT ?", (trip_id, min(limit, 1000))
        ).fetchall()
    return [dict(r) for r in reversed(rows)]


class AdminLocIn(BaseModel):
    label: str
    lat: float = Field(ge=8.0, le=13.0)  # Kerala only
    lng: float = Field(ge=74.5, le=77.6)


@app.get("/admin/hospital-locations")
def admin_hospital_locations(user: dict = Depends(admin_only)):
    with closing(db()) as c:
        saved = {r["label"]: r for r in c.execute("SELECT label, lat, lng, verified FROM hospital_locations").fetchall()}
    out = []
    for h in HOSPITALS:
        r = saved.get(h["label"])
        out.append({"label": h["label"], "district": h["district"],
                    "lat": r["lat"] if r else None, "lng": r["lng"] if r else None,
                    "verified": bool(r and r["verified"])})
    return out


@app.post("/admin/hospital-locations")
def admin_set_hospital_location(body: AdminLocIn, user: dict = Depends(admin_only)):
    """Admin checks a hospital on the map and saves its exact position."""
    if body.label not in LABELS:
        raise HTTPException(400, "Unknown hospital")
    with closing(db()) as c:
        c.execute(
            "INSERT INTO hospital_locations(label, lat, lng, updated, verified) VALUES (?,?,?,?,1) "
            "ON CONFLICT(label) DO UPDATE SET lat=excluded.lat, lng=excluded.lng, updated=excluded.updated, verified=1",
            (body.label, body.lat, body.lng, time.time()),
        )
        c.commit()
    return {"ok": True}


@app.post("/hospital/location")
def set_hospital_location(body: LocIn, user: dict = Depends(current_user)):
    """A hospital saves its exact position (call this from a device at the hospital)."""
    if user["r"] != "hospital":
        raise HTTPException(403, "Only hospitals can set their location")
    with closing(db()) as c:
        c.execute(
            "INSERT INTO hospital_locations(label, lat, lng, updated) VALUES (?,?,?,?) "
            "ON CONFLICT(label) DO UPDATE SET lat=excluded.lat, lng=excluded.lng, updated=excluded.updated",
            (user["h"], body.lat, body.lng, time.time()),
        )
        c.commit()
    return {"ok": True}


@app.post("/trips/{trip_id}/ready")
def mark_ready(trip_id: int, user: dict = Depends(current_user)):
    with closing(db()) as c:
        own_trip(c, trip_id, user, "hospital")
        c.execute("UPDATE trips SET ready=1 WHERE id=?", (trip_id,))
        add_event(c, trip_id, "Emergency room prepared")
        c.commit()
    return {"ok": True}


@app.post("/trips/{trip_id}/complete")
def complete_trip(trip_id: int, user: dict = Depends(current_user)):
    with closing(db()) as c:
        own_trip(c, trip_id, user, "paramedic")
        c.execute("UPDATE trips SET active=0 WHERE id=?", (trip_id,))
        add_event(c, trip_id, "Patient handed over, trip completed")
        c.commit()
    return {"ok": True}
