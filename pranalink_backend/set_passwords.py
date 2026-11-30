"""Gives every hospital its OWN random password and saves them in hospital_passwords.csv.

Run inside the backend folder (venv active):   python set_passwords.py
The server does not need a restart. Keep the CSV private: give each hospital only its own row.
"""
import csv
import os
import secrets
from contextlib import closing

import main

ALPHABET = "abcdefghjkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789"  # no 0/O/1/l/I confusion


def new_password(n: int = 10) -> str:
    return "".join(secrets.choice(ALPHABET) for _ in range(n))


main.init_db()
rows = []
with closing(main.db()) as c:
    for h in main.HOSPITALS:
        pw = new_password()
        salt = os.urandom(16)
        c.execute(
            "UPDATE users SET salt=?, pw_hash=? WHERE username=? AND role='hospital'",
            (salt.hex(), main.hash_pw(pw, salt), h["label"]),
        )
        rows.append((h["label"], h["district"], pw))
    c.commit()

with open("hospital_passwords.csv", "w", newline="") as f:
    w = csv.writer(f)
    w.writerow(["hospital", "district", "password"])
    w.writerows(rows)
print(f"Done: {len(rows)} hospitals now have different passwords -> hospital_passwords.csv")
