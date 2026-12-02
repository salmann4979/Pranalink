import os, math, time
from datetime import datetime, timedelta, timezone
from typing import Optional

from fastapi import FastAPI, Depends, HTTPException, status
from fastapi.middleware.cors import CORSMiddleware
from fastapi.security import HTTPBearer, HTTPAuthorizationCredentials
from pydantic import BaseModel, Field, EmailStr
from sqlalchemy import create_engine, String, Integer, Float, Boolean, DateTime, ForeignKey, Text, select
from sqlalchemy.orm import DeclarativeBase, Mapped, mapped_column, relationship, sessionmaker, Session
import jwt
from passlib.context import CryptContext
from dotenv import load_dotenv
from fastapi.middleware.cors import CORSMiddleware

app.add_middleware(
    CORSMiddleware,
    allow_origins=[
        "https://pranalink-38728.web.app",
        "https://pranalink-38728.firebaseapp.com",
    ],
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)
load_dotenv()

APP_NAME = "PranaLink API"
DATABASE_URL = os.getenv("DATABASE_URL", "sqlite:///./pranalink.db")
if DATABASE_URL.startswith("postgres://"):
    DATABASE_URL = DATABASE_URL.replace("postgres://", "postgresql+psycopg://", 1)
elif DATABASE_URL.startswith("postgresql://"):
    DATABASE_URL = DATABASE_URL.replace("postgresql://", "postgresql+psycopg://", 1)
JWT_SECRET = os.getenv("JWT_SECRET", "")
JWT_ALGORITHM = "HS256"
JWT_MINUTES = int(os.getenv("JWT_EXPIRE_MINUTES", "720"))
ADMIN_PASSWORD = os.getenv("ADMIN_PASSWORD", "")
ADMIN_EMAIL = os.getenv("ADMIN_EMAIL", "admin@pranalink.local").lower()

if not JWT_SECRET:
    # Local development only. Set a long random JWT_SECRET before deployment.
    JWT_SECRET = "LOCAL-ONLY-CHANGE-ME-" + os.urandom(24).hex()

connect_args = {"check_same_thread": False} if DATABASE_URL.startswith("sqlite") else {}
engine = create_engine(DATABASE_URL, pool_pre_ping=True, connect_args=connect_args)
SessionLocal = sessionmaker(bind=engine, autoflush=False, autocommit=False)
pwd = CryptContext(schemes=["bcrypt"], deprecated="auto")
bearer = HTTPBearer(auto_error=False)

class Base(DeclarativeBase): pass

class Driver(Base):
    __tablename__ = "drivers"
    id: Mapped[int] = mapped_column(primary_key=True)
    driver_name: Mapped[str] = mapped_column(String(120))
    phone: Mapped[str] = mapped_column(String(30))
    vehicle_no: Mapped[str] = mapped_column(String(40), unique=True, index=True)
    password_hash: Mapped[str] = mapped_column(String(255))
    status: Mapped[str] = mapped_column(String(20), default="pending", index=True)
    created: Mapped[datetime] = mapped_column(DateTime, default=datetime.utcnow)

class Hospital(Base):
    __tablename__ = "hospitals"
    id: Mapped[int] = mapped_column(primary_key=True)
    name: Mapped[str] = mapped_column(String(180))
    email: Mapped[str] = mapped_column(String(255), unique=True, index=True)
    phone: Mapped[str] = mapped_column(String(30))
    district: Mapped[str] = mapped_column(String(80))
    address: Mapped[str] = mapped_column(Text)
    password_hash: Mapped[str] = mapped_column(String(255))
    lat: Mapped[Optional[float]] = mapped_column(Float, nullable=True)
    lng: Mapped[Optional[float]] = mapped_column(Float, nullable=True)
    created: Mapped[datetime] = mapped_column(DateTime, default=datetime.utcnow)

class Trip(Base):
    __tablename__ = "trips"
    id: Mapped[int] = mapped_column(primary_key=True)
    driver_id: Mapped[int] = mapped_column(ForeignKey("drivers.id"), index=True)
    hospital_id: Mapped[Optional[int]] = mapped_column(ForeignKey("hospitals.id"), nullable=True, index=True)
    patient_name: Mapped[str] = mapped_column(String(120))
    age: Mapped[int] = mapped_column(Integer)
    complaint: Mapped[str] = mapped_column(Text)
    hospital: Mapped[str] = mapped_column(String(220))
    status: Mapped[str] = mapped_column(String(20), default="active", index=True)
    ready: Mapped[bool] = mapped_column(Boolean, default=False)
    created: Mapped[datetime] = mapped_column(DateTime, default=datetime.utcnow)
    completed: Mapped[Optional[datetime]] = mapped_column(DateTime, nullable=True)

class Location(Base):
    __tablename__ = "locations"
    id: Mapped[int] = mapped_column(primary_key=True)
    trip_id: Mapped[int] = mapped_column(ForeignKey("trips.id"), index=True)
    lat: Mapped[float] = mapped_column(Float)
    lng: Mapped[float] = mapped_column(Float)
    speed: Mapped[Optional[float]] = mapped_column(Float, nullable=True)
    created: Mapped[datetime] = mapped_column(DateTime, default=datetime.utcnow)

class PatientLocation(Base):
    __tablename__ = "patient_locations"
    id: Mapped[int] = mapped_column(primary_key=True)
    trip_id: Mapped[int] = mapped_column(ForeignKey("trips.id"), index=True)
    lat: Mapped[float] = mapped_column(Float)
    lng: Mapped[float] = mapped_column(Float)
    created: Mapped[datetime] = mapped_column(DateTime, default=datetime.utcnow)

class Vital(Base):
    __tablename__ = "vitals"
    id: Mapped[int] = mapped_column(primary_key=True)
    trip_id: Mapped[int] = mapped_column(ForeignKey("trips.id"), index=True)
    hr: Mapped[Optional[float]] = mapped_column(Float, nullable=True)
    spo2: Mapped[Optional[float]] = mapped_column(Float, nullable=True)
    temp: Mapped[Optional[float]] = mapped_column(Float, nullable=True)
    sbp: Mapped[Optional[float]] = mapped_column(Float, nullable=True)
    dbp: Mapped[Optional[float]] = mapped_column(Float, nullable=True)
    source: Mapped[str] = mapped_column(String(40), default="esp32")
    created: Mapped[datetime] = mapped_column(DateTime, default=datetime.utcnow)

class Event(Base):
    __tablename__ = "events"
    id: Mapped[int] = mapped_column(primary_key=True)
    trip_id: Mapped[int] = mapped_column(ForeignKey("trips.id"), index=True)
    text: Mapped[str] = mapped_column(String(255))
    created: Mapped[datetime] = mapped_column(DateTime, default=datetime.utcnow)

class HospitalDirectoryLocation(Base):
    __tablename__ = "hospital_directory_locations"
    id: Mapped[int] = mapped_column(primary_key=True)
    label: Mapped[str] = mapped_column(String(220), unique=True, index=True)
    district: Mapped[str] = mapped_column(String(80), default="")
    lat: Mapped[Optional[float]] = mapped_column(Float, nullable=True)
    lng: Mapped[Optional[float]] = mapped_column(Float, nullable=True)
    verified: Mapped[bool] = mapped_column(Boolean, default=False)

Base.metadata.create_all(engine)
app = FastAPI(title=APP_NAME, version="1.0.0")
app.add_middleware(CORSMiddleware, allow_origins=os.getenv("CORS_ORIGINS", "*").split(","), allow_credentials=False, allow_methods=["GET","POST","OPTIONS"], allow_headers=["Authorization","Content-Type"])

class LoginIn(BaseModel):
    role: str
    username: str
    password: str
class AdminLoginIn(BaseModel): password: str
class DriverIn(BaseModel):
    driver_name: str = Field(min_length=2, max_length=120)
    phone: str = Field(min_length=6, max_length=30)
    vehicle_no: str = Field(min_length=3, max_length=40)
    password: str = Field(min_length=8, max_length=128)
class HospitalIn(BaseModel):
    name: str = Field(min_length=2, max_length=180)
    email: EmailStr
    phone: str = Field(min_length=6, max_length=30)
    district: str = Field(min_length=2, max_length=80)
    address: str = Field(min_length=5, max_length=1000)
    password: str = Field(min_length=8, max_length=128)
class TripIn(BaseModel):
    patient_name: str = Field(min_length=1, max_length=120)
    age: int = Field(ge=0, le=120)
    complaint: str = Field(min_length=1, max_length=2000)
    hospital: str = Field(min_length=2, max_length=220)
    hospital_id: Optional[int] = None
class LocationIn(BaseModel):
    lat: float = Field(ge=-90, le=90)
    lng: float = Field(ge=-180, le=180)
    speed: Optional[float] = Field(default=None, ge=0, le=400)
class VitalsIn(BaseModel):
    hr: Optional[float] = Field(default=None, ge=0, le=300)
    spo2: Optional[float] = Field(default=None, ge=0, le=100)
    temp: Optional[float] = Field(default=None, ge=20, le=50)
    sbp: Optional[float] = Field(default=None, ge=0, le=300)
    dbp: Optional[float] = Field(default=None, ge=0, le=200)
class DirectoryLocationIn(BaseModel):
    label: str
    lat: float = Field(ge=-90, le=90)
    lng: float = Field(ge=-180, le=180)


def db_dep():
    db = SessionLocal()
    try: yield db
    finally: db.close()

def token_for(role: str, subject: str, entity_id: Optional[int] = None):
    now = datetime.now(timezone.utc)
    return jwt.encode({"sub": subject, "role": role, "entity_id": entity_id, "iat": now, "exp": now + timedelta(minutes=JWT_MINUTES)}, JWT_SECRET, algorithm=JWT_ALGORITHM)

def current_user(creds: HTTPAuthorizationCredentials = Depends(bearer), db: Session = Depends(db_dep)):
    if not creds: raise HTTPException(401, "Authentication required")
    try: payload = jwt.decode(creds.credentials, JWT_SECRET, algorithms=[JWT_ALGORITHM])
    except jwt.PyJWTError: raise HTTPException(401, "Invalid or expired session")
    role = payload.get("role")
    if role == "admin": return {"role":"admin", "id":None}
    entity_id = payload.get("entity_id")
    if role == "driver":
        obj = db.get(Driver, entity_id)
        if not obj or obj.status != "approved": raise HTTPException(403, "Driver account is not approved")
    elif role == "hospital":
        obj = db.get(Hospital, entity_id)
        if not obj: raise HTTPException(401, "Hospital account not found")
    else: raise HTTPException(401, "Invalid role")
    return {"role":role, "id":entity_id}

def require_admin(u=Depends(current_user)):
    if u["role"] != "admin": raise HTTPException(403, "Admin access required")
    return u

def trip_access(db: Session, trip_id: int, u):
    trip = db.get(Trip, trip_id)
    if not trip: raise HTTPException(404, "Trip not found")
    if u["role"] == "driver" and trip.driver_id != u["id"]: raise HTTPException(403, "Not your trip")
    if u["role"] == "hospital" and trip.hospital_id != u["id"]: raise HTTPException(403, "Trip is not assigned to this hospital")
    return trip

def add_event(db, trip_id, message):
    db.add(Event(trip_id=trip_id, text=message)); db.commit()

def haversine(a,b,c,d):
    r=6371.0; p1,p2=math.radians(a),math.radians(c); dp=math.radians(c-a); dl=math.radians(d-b)
    x=math.sin(dp/2)**2+math.cos(p1)*math.cos(p2)*math.sin(dl/2)**2
    return 2*r*math.asin(math.sqrt(x))

def trip_json(db: Session, t: Trip):
    loc=db.scalar(select(Location).where(Location.trip_id==t.id).order_by(Location.id.desc()).limit(1))
    vit=db.scalar(select(Vital).where(Vital.trip_id==t.id).order_by(Vital.id.desc()).limit(1))
    hl=db.get(Hospital,t.hospital_id) if t.hospital_id else None
    events=db.scalars(select(Event).where(Event.trip_id==t.id).order_by(Event.id.desc()).limit(30)).all()
    distance=None
    if loc and hl and hl.lat is not None and hl.lng is not None: distance=round(haversine(loc.lat,loc.lng,hl.lat,hl.lng),2)
    return {"id":t.id,"patient_name":t.patient_name,"age":t.age,"complaint":t.complaint,"hospital":t.hospital,"hospital_id":t.hospital_id,"ready":t.ready,"eta_seconds":int((distance or 0)*90),"status":t.status,"latest":({"hr":vit.hr,"spo2":vit.spo2,"temp":vit.temp,"sbp":vit.sbp,"dbp":vit.dbp,"source":vit.source,"created":vit.created.timestamp()} if vit else None),"location":({"lat":loc.lat,"lng":loc.lng,"speed":loc.speed} if loc else None),"hospital_location":({"lat":hl.lat,"lng":hl.lng,"exact":True} if hl and hl.lat is not None else None),"distance_km":distance,"events":[{"ts":e.created.replace(tzinfo=timezone.utc).timestamp(),"text":e.text} for e in events]}

@app.get("/")
def root(): return {"service":APP_NAME,"status":"ok","docs":"/docs"}
@app.get("/health")
def health(): return {"status":"ok","database":"connected"}

@app.post("/auth/admin-login")
def admin_login(data: AdminLoginIn):
    if not ADMIN_PASSWORD: raise HTTPException(503,"ADMIN_PASSWORD is not configured on the server")
    if not __import__('hmac').compare_digest(data.password, ADMIN_PASSWORD): raise HTTPException(401,"Incorrect admin password")
    return {"token":token_for("admin",ADMIN_EMAIL),"role":"admin"}

@app.post("/auth/login")
def login(data: LoginIn, db: Session=Depends(db_dep)):
    role=data.role.lower().strip()
    if role in ("driver","paramedic","ambulance"):
        obj=db.scalar(select(Driver).where(Driver.vehicle_no==data.username.strip().upper()))
        if not obj or not pwd.verify(data.password,obj.password_hash): raise HTTPException(401,"Invalid vehicle number or password")
        if obj.status=="pending": raise HTTPException(403,"Your driver account is waiting for admin approval")
        if obj.status!="approved": raise HTTPException(403,"Driver account is not active")
        return {"token":token_for("driver",obj.vehicle_no,obj.id),"role":"driver","driver_name":obj.driver_name,"vehicle_no":obj.vehicle_no}
    if role=="hospital":
        obj=db.scalar(select(Hospital).where(Hospital.email==data.username.lower().strip()))
        if not obj or not pwd.verify(data.password,obj.password_hash): raise HTTPException(401,"Invalid hospital email or password")
        return {"token":token_for("hospital",obj.email,obj.id),"role":"hospital","hospital_id":obj.id,"hospital_name":obj.name}
    if role=="admin": raise HTTPException(400,"Use /auth/admin-login for password-only admin login")
    raise HTTPException(400,"Unknown login role")

@app.post("/drivers/register",status_code=201)
def register_driver(data: DriverIn, db: Session=Depends(db_dep)):
    vehicle=data.vehicle_no.strip().upper()
    if db.scalar(select(Driver).where(Driver.vehicle_no==vehicle)): raise HTTPException(409,"Vehicle number is already registered")
    obj=Driver(driver_name=data.driver_name.strip(),phone=data.phone.strip(),vehicle_no=vehicle,password_hash=pwd.hash(data.password),status="pending")
    db.add(obj); db.commit(); db.refresh(obj)
    return {"id":obj.id,"status":obj.status,"message":"Registration received. Wait for admin approval."}

@app.post("/hospitals/register",status_code=201)
def register_hospital(data: HospitalIn, db: Session=Depends(db_dep)):
    email=str(data.email).lower()
    if db.scalar(select(Hospital).where(Hospital.email==email)): raise HTTPException(409,"This email is already registered")
    obj=Hospital(name=data.name.strip(),email=email,phone=data.phone.strip(),district=data.district.strip(),address=data.address.strip(),password_hash=pwd.hash(data.password))
    db.add(obj); db.commit(); db.refresh(obj)
    return {"id":obj.id,"role":"hospital","message":"Hospital registered. You can sign in now."}

@app.get("/admin/drivers")
def admin_drivers(status_filter: Optional[str]=None, status: Optional[str]=None, u=Depends(require_admin), db: Session=Depends(db_dep)):
    filt=status or status_filter
    q=select(Driver)
    if filt: q=q.where(Driver.status==filt)
    rows=db.scalars(q.order_by(Driver.created.desc())).all()
    return [{"id":d.id,"driver_name":d.driver_name,"phone":d.phone,"vehicle_no":d.vehicle_no,"status":d.status,"created":d.created.replace(tzinfo=timezone.utc).timestamp()} for d in rows]

@app.get("/admin/drivers/pending")
def admin_pending(u=Depends(require_admin), db: Session=Depends(db_dep)):
    return admin_drivers("pending",None,u,db)

@app.post("/admin/drivers/{driver_id}/approve")
def approve_driver(driver_id:int,u=Depends(require_admin),db:Session=Depends(db_dep)):
    d=db.get(Driver,driver_id)
    if not d: raise HTTPException(404,"Driver not found")
    d.status="approved"; db.commit(); return {"id":d.id,"status":d.status}
@app.post("/admin/drivers/{driver_id}/reject")
def reject_driver(driver_id:int,u=Depends(require_admin),db:Session=Depends(db_dep)):
    d=db.get(Driver,driver_id)
    if not d: raise HTTPException(404,"Driver not found")
    d.status="rejected"; db.commit(); return {"id":d.id,"status":d.status}
@app.post("/admin/drivers/{driver_id}/block")
def block_driver(driver_id:int,u=Depends(require_admin),db:Session=Depends(db_dep)):
    d=db.get(Driver,driver_id)
    if not d: raise HTTPException(404,"Driver not found")
    d.status="blocked"; db.commit(); return {"id":d.id,"status":d.status}

@app.get("/admin/hospital-locations")
def admin_hospital_locations(u=Depends(require_admin),db:Session=Depends(db_dep)):
    rows=db.scalars(select(HospitalDirectoryLocation).order_by(HospitalDirectoryLocation.label)).all()
    result=[{"id":x.id,"label":x.label,"district":x.district,"lat":x.lat,"lng":x.lng,"verified":x.verified} for x in rows]
    accounts=db.scalars(select(Hospital).order_by(Hospital.name)).all()
    known={x["label"].lower() for x in result}
    for h in accounts:
        if h.name.lower() not in known:
            result.append({"id":-h.id,"label":h.name,"district":h.district,"lat":h.lat,"lng":h.lng,"verified":h.lat is not None and h.lng is not None})
    return result
@app.post("/admin/hospital-locations")
def save_directory_location(data:DirectoryLocationIn,u=Depends(require_admin),db:Session=Depends(db_dep)):
    x=db.scalar(select(HospitalDirectoryLocation).where(HospitalDirectoryLocation.label==data.label))
    if not x: x=HospitalDirectoryLocation(label=data.label); db.add(x)
    x.lat=data.lat; x.lng=data.lng; x.verified=True
    h=db.scalar(select(Hospital).where(Hospital.name.ilike(data.label.strip())))
    if h: h.lat=data.lat; h.lng=data.lng
    db.commit(); return {"ok":True}

@app.post("/trips")
def create_trip(data:TripIn,u=Depends(current_user),db:Session=Depends(db_dep)):
    if u["role"]!="driver": raise HTTPException(403,"Only an approved ambulance driver can create a trip")
    hid=data.hospital_id
    if hid is None:
        # Exact email/registered hospital name match only; do not guess by similar labels.
        label_name=data.hospital.split(",")[0].strip()
        h=db.scalar(select(Hospital).where(Hospital.name.ilike(label_name)))
        if h: hid=h.id
    if hid is not None and not db.get(Hospital,hid): raise HTTPException(404,"Hospital account not found")
    t=Trip(driver_id=u["id"],hospital_id=hid,patient_name=data.patient_name.strip(),age=data.age,complaint=data.complaint.strip(),hospital=data.hospital.strip())
    db.add(t); db.commit(); db.refresh(t); add_event(db,t.id,"Emergency alert sent to hospital")
    return trip_json(db,t)

@app.get("/trips")
def list_trips(u=Depends(current_user),db:Session=Depends(db_dep)):
    q=select(Trip).where(Trip.status=="active")
    if u["role"]=="driver": q=q.where(Trip.driver_id==u["id"])
    elif u["role"]=="hospital": q=q.where(Trip.hospital_id==u["id"])
    else: raise HTTPException(403,"Not allowed")
    return [trip_json(db,t) for t in db.scalars(q.order_by(Trip.created.desc())).all()]

@app.get("/trips/{trip_id}")
def get_trip(trip_id:int,u=Depends(current_user),db:Session=Depends(db_dep)):
    t=trip_access(db,trip_id,u); return trip_json(db,t)

@app.post("/trips/{trip_id}/location")
def ambulance_location(trip_id:int,data:LocationIn,u=Depends(current_user),db:Session=Depends(db_dep)):
    if u["role"]!="driver": raise HTTPException(403,"Only the assigned driver can send ambulance GPS")
    t=trip_access(db,trip_id,u); db.add(Location(trip_id=t.id,lat=data.lat,lng=data.lng,speed=data.speed)); db.commit(); return {"ok":True}
@app.get("/trips/{trip_id}/track")
def trip_track(trip_id:int,limit:int=300,u=Depends(current_user),db:Session=Depends(db_dep)):
    t=trip_access(db,trip_id,u)
    rows=db.scalars(select(Location).where(Location.trip_id==t.id).order_by(Location.id.desc()).limit(min(max(limit,1),1000))).all()
    return [{"lat":x.lat,"lng":x.lng,"speed":x.speed,"ts":x.created.replace(tzinfo=timezone.utc).timestamp()} for x in reversed(rows)]
@app.post("/trips/{trip_id}/ready")
def trip_ready(trip_id:int,u=Depends(current_user),db:Session=Depends(db_dep)):
    if u["role"]!="hospital": raise HTTPException(403,"Hospital account required")
    t=trip_access(db,trip_id,u); t.ready=True; db.commit(); add_event(db,t.id,"Hospital confirmed emergency room readiness"); return {"ready":True}
@app.post("/trips/{trip_id}/complete")
def trip_complete(trip_id:int,u=Depends(current_user),db:Session=Depends(db_dep)):
    if u["role"]!="driver": raise HTTPException(403,"Assigned driver required")
    t=trip_access(db,trip_id,u); t.status="completed"; t.completed=datetime.utcnow(); db.commit(); add_event(db,t.id,"Trip marked completed"); return {"status":"completed"}
@app.post("/trips/{trip_id}/patient-location")
def patient_location(trip_id:int,data:LocationIn,u=Depends(current_user),db:Session=Depends(db_dep)):
    if u["role"] not in ("driver","hospital"): raise HTTPException(403,"Not allowed")
    t=trip_access(db,trip_id,u); db.add(PatientLocation(trip_id=t.id,lat=data.lat,lng=data.lng)); db.commit(); return {"ok":True}

@app.post("/trips/{trip_id}/vitals")
def receive_sensor_vitals(trip_id:int,data:VitalsIn,u=Depends(current_user),db:Session=Depends(db_dep)):
    # Authenticated endpoint is not exposed to ordinary dashboard users: configure a device token in production.
    raise HTTPException(501,"ESP32 device authentication is not configured yet. No simulated vitals are accepted.")
@app.get("/trips/{trip_id}/vitals")
def get_vitals(trip_id:int,u=Depends(current_user),db:Session=Depends(db_dep)):
    t=trip_access(db,trip_id,u)
    rows=db.scalars(select(Vital).where(Vital.trip_id==t.id).order_by(Vital.id.desc()).limit(100)).all()
    return [{"hr":v.hr,"spo2":v.spo2,"temp":v.temp,"sbp":v.sbp,"dbp":v.dbp,"source":v.source,"created":v.created.replace(tzinfo=timezone.utc).timestamp()} for v in reversed(rows)]

@app.post("/hospital/location")
def hospital_location(data:LocationIn,u=Depends(current_user),db:Session=Depends(db_dep)):
    if u["role"]!="hospital": raise HTTPException(403,"Hospital account required")
    h=db.get(Hospital,u["id"]); h.lat=data.lat; h.lng=data.lng; db.commit(); return {"ok":True}

@app.get("/admin/overview")
def admin_overview(u=Depends(require_admin),db:Session=Depends(db_dep)):
    return {"pending_drivers":len(db.scalars(select(Driver).where(Driver.status=="pending")).all()),"approved_drivers":len(db.scalars(select(Driver).where(Driver.status=="approved")).all()),"hospitals":len(db.scalars(select(Hospital)).all()),"active_trips":len(db.scalars(select(Trip).where(Trip.status=="active")).all())}
