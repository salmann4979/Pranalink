# PranaLink backend (FastAPI + SQLite)

## Run
    cd pranalink_backend
    source .venv/bin/activate        # first time: python3 -m venv .venv && pip install -r requirements.txt
    export ADMIN_PASSWORD='ChooseAStrongOne1'     # English letters and numbers
    uvicorn main:app --reload --port 8001

- API docs: http://localhost:8001/docs
- Admin page: http://localhost:8001/admin  (approve drivers, verify hospital locations)

## Accounts
- Driver: registers in the app (name, phone, vehicle number, password) -> pending -> admin approves.
- Hospitals: own password each (python set_passwords.py -> hospital_passwords.csv).

## Live tracking
- Driver phone sends GPS to POST /trips/{id}/location every 5 seconds (app switch "Use phone GPS").
- Switch off = Demo Mode: the server moves a fake ambulance towards the hospital.
- Distance is straight-line and ETA is a rough estimate (not road routing).

## Hospital locations (needed for the map and distance)
1. python geocode_hospitals.py     # needs internet, 2-3 minutes, saves guesses as NOT verified
2. Open /admin -> Hospital locations -> check each one on Google Maps -> paste "lat, lng" -> Save
   (Saved = verified. The app shows a warning for hospitals that are not verified.)
3. Or a hospital can save its own exact spot from its device (button in the hospital screen).

## Files
- main.py               the server
- admin.html            admin page (served at /admin)
- hospitals.json        Kerala hospital list (major hospitals only)
- set_passwords.py      gives every hospital its own password
- geocode_hospitals.py  pre-fills hospital map locations (unverified)
- ambulance.db          the database (created automatically, do not delete)
