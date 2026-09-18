#!/usr/bin/env python3
"""Vireo demo-environment seeder — build a believable FAKE mail store.

Called by scripts/demo-env.sh (see it for the full flow). This script:
  1. Generates a deterministic demo corpus for two fake accounts
     (persona "Sam Finch") — personal notes, school mail, receipts,
     notifications, security codes, travel, promotions, a calendar invite.
  2. Optionally ports a few REAL newsletters (Medium / NYT) from the
     maintainer's live store, sanitized: all headers dropped except
     From/Subject/MIME, To rewritten to the demo address, real addresses
     and the real name replaced inside decoded text parts, fresh
     Message-IDs and demo-timeline dates.
  3. APPENDs everything into the demo Dovecot fixture over IMAP
     (with \\Seen / \\Flagged so read/starred state arrives via mbsync).
  4. Writes the demo VIREO_DATA_DIR: config.json (accounts, server,
     nests, workflows, on-device-only LLM block), notmuch-config,
     mbsyncrc, token files, and tags.batch (kind/* flock tags) for
     `notmuch tag --batch` after the first index.

Usage:
  demo-env-seed.py --demo-dir DIR --port 11143 --helpers /Applications/Vireo.app/Contents/Helpers
"""

import argparse
import base64
import email
import email.policy
import imaplib
import json
import math
import os
import random
import struct
import subprocess
import sys
import time
import uuid
import zlib
from email.mime.image import MIMEImage
from email.mime.multipart import MIMEMultipart
from email.mime.text import MIMEText
from email.utils import formatdate

DEMO_PASSWORD = "vireo-demo"

PERSONAL = {
    "addr": "sam@vireodemo.com", "name": "Sam Finch",
    "maildir": "sam_vireodemo_com", "display": "Personal",
    "fromName": "Sam Finch",
}
STUDIO = {
    "addr": "hello@littlewing.studio", "name": "Little Wing Studio",
    "maildir": "hello_littlewing_studio", "display": "Little Wing Studio",
    "fromName": "Sam Finch | Little Wing Studio",
}

rng = random.Random(42)


def ci_regex(domain):
    """Case-insensitive notmuch from-regex, matching the app's chip→query form."""
    out = []
    for ch in domain:
        if ch.isalpha():
            out.append(f"[{ch.lower()}{ch.upper()}]")
        elif ch == ".":
            out.append(r"\.")
        else:
            out.append(ch)
    return "from:/.*@" + "".join(out) + "/"


def demo_uuid():
    return str(uuid.UUID(int=rng.getrandbits(128), version=4)).upper()


# ---------------------------------------------------------------- images
# Procedural "photos" — pure stdlib (no PIL on a stock Mac). Smooth gradients
# + light noise compress well and read as photographs at message-body size.

def _png(buf, w, h):
    raw = b"".join(b"\x00" + bytes(row) for row in buf)
    def chunk(tag, data):
        c = tag + data
        return struct.pack(">I", len(data)) + c + struct.pack(">I", zlib.crc32(c))
    return (b"\x89PNG\r\n\x1a\n"
            + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw, 7)) + chunk(b"IEND", b""))


def _canvas(w, h):
    return [bytearray(3 * w) for _ in range(h)]


def _put(buf, w, h, x, y, r, g, b, a=1.0):
    if 0 <= x < w and 0 <= y < h:
        row, i = buf[int(y)], 3 * int(x)
        row[i] = min(255, int(row[i] * (1 - a) + r * a))
        row[i + 1] = min(255, int(row[i + 1] * (1 - a) + g * a))
        row[i + 2] = min(255, int(row[i + 2] * (1 - a) + b * a))


def _lerp3(c1, c2, t):
    return tuple(int(a + (b - a) * t) for a, b in zip(c1, c2))


def img_sunset_lake(w=880, h=580):
    buf, horizon = _canvas(w, h), int(h * 0.56)
    cx, cy = int(w * 0.63), horizon - 18
    for y in range(h):
        if y < horizon:
            t = y / horizon
            c = _lerp3((68, 58, 110), (236, 128, 76), t / 0.62) if t < 0.62 \
                else _lerp3((236, 128, 76), (252, 206, 128), (t - 0.62) / 0.38)
        else:
            t = min(1.0, (2 * horizon - y) / horizon)
            base = _lerp3((68, 58, 110), (244, 168, 100), t)
            rip = 1 + 0.035 * math.sin(y * 0.85) * math.cos(y * 0.13)
            c = tuple(int(v * 0.60 * rip) for v in base)
        row = buf[y]
        for x in range(w):
            r, g, b = c
            d = math.hypot(x - cx, y - cy)
            if y < horizon:
                if d < 24:
                    r, g, b = 255, 244, 210
                glow = 95 * math.exp(-d / 75)
                r, g, b = r + glow, g + glow * 0.7, b + glow * 0.35
                hill = horizon - (16 + 11 * math.sin(x * 0.011 + 1.7)
                                  + 7 * math.sin(x * 0.033 + 0.4) + 4 * math.sin(x * 0.07))
                if y > hill:
                    r, g, b = 34, 28, 52
            else:
                lane = 13 + 7 * math.sin(y * 0.35)
                f = (math.exp(-((x - cx) / (1.6 * lane)) ** 2)
                     * max(0.0, 1 - (y - horizon) / (h - horizon)) * 0.55)
                r, g, b = r + 140 * f, g + 90 * f, b + 40 * f
            v = 1 - 0.35 * (((x / w - 0.5) ** 2 + (y / h - 0.5) ** 2) / 0.5)
            i = 3 * x
            row[i], row[i + 1], row[i + 2] = (min(255, int(r * v)), min(255, int(g * v)),
                                              min(255, int(b * v)))
    return _png(buf, w, h)


def img_meteor_sky(w=880, h=580):
    r2 = random.Random(7)
    buf, tree = _canvas(w, h), int(h * 0.86)
    for y in range(h):
        c = _lerp3((9, 11, 32), (27, 39, 76), y / h)
        row = buf[y]
        for x in range(w):
            band = 14 * math.exp(-((x * 0.6 + y * 0.8 - 0.7 * w) / 160) ** 2)
            i = 3 * x
            row[i], row[i + 1], row[i + 2] = (int(c[0] + band), int(c[1] + band),
                                              int(c[2] + band * 1.2))
    for _ in range(420):
        x, y = r2.randrange(w), r2.randrange(tree)
        br = r2.choice((90, 120, 160, 200, 235))
        _put(buf, w, h, x, y, br, br, min(255, br + 15))
        if br > 190:
            for dx, dy in ((1, 0), (-1, 0), (0, 1), (0, -1)):
                _put(buf, w, h, x + dx, y + dy, br, br, br, 0.35)
    for sx, sy, ln, ang in ((0.18, 0.16, 130, 0.55), (0.62, 0.09, 170, 0.62), (0.44, 0.30, 90, 0.50)):
        x0, y0 = sx * w, sy * h
        for s in range(ln):
            fade = (1 - s / ln)
            _put(buf, w, h, x0 + s * math.cos(ang), y0 + s * math.sin(ang),
                 235, 240, 255, 0.75 * fade)
    for x in range(w):
        top = tree - (10 + 8 * math.sin(x * 0.05) + 5 * math.sin(x * 0.13 + 2)
                      + (6 if int(x / 17) % 2 else 0))
        for y in range(int(top), h):
            i = 3 * x
            buf[y][i], buf[y][i + 1], buf[y][i + 2] = 6, 9, 16
    return _png(buf, w, h)


def img_moodboard(w=960, h=660):
    buf = _canvas(w, h)
    for y in range(h):
        row = buf[y]
        for x in range(w):
            i = 3 * x
            row[i], row[i + 1], row[i + 2] = 246, 243, 237
    swatches = [(196, 112, 82), (152, 162, 130), (236, 226, 206),
                (64, 62, 60), (132, 152, 166), (212, 182, 142)]
    margin, gap, cols = 48, 26, 3
    sw = (w - 2 * margin - (cols - 1) * gap) // cols
    sh = (h - 2 * margin - gap) // 2
    for n, (r, g, b) in enumerate(swatches):
        x0 = margin + (n % cols) * (sw + gap)
        y0 = margin + (n // cols) * (sh + gap)
        for y in range(y0, y0 + sh):
            shade = 1 - 0.10 * (y - y0) / sh
            for x in range(x0, x0 + sw):
                dx = max(0, max(x0 + 18 - x, x - (x0 + sw - 18)))
                dy = max(0, max(y0 + 18 - y, y - (y0 + sh - 18)))
                if dx * dx + dy * dy > 18 * 18:
                    continue
                i = 3 * x
                buf[y][i], buf[y][i + 1], buf[y][i + 2] = (int(r * shade), int(g * shade),
                                                           int(b * shade))
    return _png(buf, w, h)


def img_garden_morning(w=880, h=580):
    r2 = random.Random(11)
    buf, horizon = _canvas(w, h), int(h * 0.48)
    for y in range(h):
        if y < horizon:
            c = _lerp3((150, 188, 224), (222, 234, 242), y / horizon)
        else:
            c = _lerp3((104, 146, 80), (56, 96, 48), (y - horizon) / (h - horizon))
        row = buf[y]
        for x in range(w):
            r, g, b = c
            glow = 70 * math.exp(-math.hypot(x - 0.2 * w, y - 0.12 * h) / 130)
            i = 3 * x
            row[i], row[i + 1], row[i + 2] = (min(255, int(r + glow)),
                                              min(255, int(g + glow * 0.9)),
                                              min(255, int(b + glow * 0.6)))
    for _ in range(90):
        x, y = r2.randrange(w), r2.randrange(horizon + 16, h - 4)
        col = r2.choice(((228, 92, 92), (242, 204, 84), (248, 248, 248), (216, 130, 180)))
        size = 1 + (y - horizon) * 3 // (h - horizon)
        for dx in range(-size, size + 1):
            for dy in range(-size, size + 1):
                if dx * dx + dy * dy <= size * size:
                    _put(buf, w, h, x + dx, y + dy, *col, 0.9)
    return _png(buf, w, h)


# ---------------------------------------------------------------- corpus

def msg_bytes(from_name, from_addr, to_name, to_addr, subject, ts, mid,
              body=None, html=None, refs=None, list_unsub=None):
    lines = [
        f"From: {from_name} <{from_addr}>",
        f"To: {to_name} <{to_addr}>",
        f"Subject: {subject}",
        f"Date: {formatdate(ts)}",
        f"Message-ID: <{mid}>",
        "MIME-Version: 1.0",
    ]
    if refs:
        lines.append(f"In-Reply-To: <{refs[-1]}>")
        lines.append("References: " + " ".join(f"<{r}>" for r in refs))
    if list_unsub:
        lines.append(f"List-Unsubscribe: <{list_unsub}>")
        lines.append("List-Unsubscribe-Post: List-Unsubscribe=One-Click")
    if html:
        lines.append('Content-Type: text/html; charset="utf-8"')
        payload = html
    else:
        lines.append('Content-Type: text/plain; charset="utf-8"')
        payload = body or ""
    lines.append("Content-Transfer-Encoding: 8bit")
    return ("\r\n".join(lines) + "\r\n\r\n" + payload.replace("\n", "\r\n")).encode("utf-8")


def _mime_headers(msg, from_name, from_addr, to_name, to_addr, subject, ts, mid, refs):
    msg["From"] = f"{from_name} <{from_addr}>"
    msg["To"] = f"{to_name} <{to_addr}>"
    msg["Subject"] = subject
    msg["Date"] = formatdate(ts)
    msg["Message-ID"] = f"<{mid}>"
    if refs:
        msg["In-Reply-To"] = f"<{refs[-1]}>"
        msg["References"] = " ".join(f"<{r}>" for r in refs)


def msg_with_inline_images(from_name, from_addr, to_name, to_addr, subject, ts, mid,
                           html, images, refs=None):
    """multipart/related: HTML referencing cid: images — renders immediately."""
    msg = MIMEMultipart("related")
    _mime_headers(msg, from_name, from_addr, to_name, to_addr, subject, ts, mid, refs)
    msg.attach(MIMEText(html, "html", "utf-8"))
    for cid, data in images:
        img = MIMEImage(data, "png")
        img.add_header("Content-ID", f"<{cid}>")
        img.add_header("Content-Disposition", "inline", filename=f"{cid}.png")
        msg.attach(img)
    return msg.as_bytes()


def msg_with_attachment(from_name, from_addr, to_name, to_addr, subject, ts, mid,
                        body, attachments, refs=None):
    """multipart/mixed: plain text + real image attachments (chip in the UI)."""
    msg = MIMEMultipart("mixed")
    _mime_headers(msg, from_name, from_addr, to_name, to_addr, subject, ts, mid, refs)
    msg.attach(MIMEText(body, "plain", "utf-8"))
    for filename, data in attachments:
        img = MIMEImage(data, "png")
        img.add_header("Content-Disposition", "attachment", filename=filename)
        msg.attach(img)
    return msg.as_bytes()


def photo_html(intro, cids, outro=""):
    imgs = "".join(
        f'<p><img src="cid:{c}" alt="photo" style="max-width:100%;border-radius:10px"></p>'
        for c in cids)
    tail = f"<p>{outro}</p>" if outro else ""
    return (f'<div style="font-family:-apple-system,Helvetica,sans-serif;color:#222;'
            f'max-width:640px"><p>{intro}</p>{imgs}{tail}</div>')


def receipt_html(store, items, total, order_no):
    rows = "".join(
        f'<tr><td style="padding:6px 12px 6px 0">{name}</td>'
        f'<td style="padding:6px 0;text-align:right">${price}</td></tr>'
        for name, price in items)
    return f"""<div style="font-family:-apple-system,Helvetica,sans-serif;max-width:520px;margin:0 auto;color:#222">
<h2 style="font-weight:600">{store}</h2>
<p>Thanks for your order! Here's your receipt.</p>
<p style="color:#666">Order {order_no}</p>
<table style="border-collapse:collapse;width:100%">{rows}
<tr><td style="padding:10px 12px 0 0;border-top:1px solid #ddd"><strong>Total</strong></td>
<td style="padding:10px 0 0;border-top:1px solid #ddd;text-align:right"><strong>${total}</strong></td></tr></table>
<p style="color:#888;font-size:12px;margin-top:24px">Questions? Just reply to this email.</p></div>"""


def build_corpus(now):
    """Return a list of message dicts for both accounts."""
    msgs = []
    seq = [0]

    def add(acct, folder, from_name, from_addr, subject, days, hour, kind,
            body=None, html=None, read=True, flagged=False, refs=None,
            to=None, minute=None, list_unsub=None, images=None, attach=None):
        seq[0] += 1
        mid = f"demo-{seq[0]:03d}@vireodemo.com"
        # place at the given local hour of that day
        lt = time.localtime(now - days * 86400)
        ts = time.mktime((lt.tm_year, lt.tm_mon, lt.tm_mday, hour,
                          minute if minute is not None else rng.randrange(60),
                          rng.randrange(60), 0, 0, -1))
        if ts > now:   # same-day message "later today" — pull it just behind now
            ts = now - rng.randrange(600, 3600)
        to_name, to_addr = to or (acct["name"], acct["addr"])
        if images:
            raw = msg_with_inline_images(from_name, from_addr, to_name, to_addr,
                                         subject, ts, mid, html, images, refs=refs)
        elif attach:
            raw = msg_with_attachment(from_name, from_addr, to_name, to_addr,
                                      subject, ts, mid, body, attach, refs=refs)
        else:
            raw = msg_bytes(from_name, from_addr, to_name, to_addr, subject, ts, mid,
                            body=body, html=html, refs=refs, list_unsub=list_unsub)
        msgs.append(dict(acct=acct, folder=folder, kind=kind, read=read,
                         flagged=flagged, ts=ts, mid=mid, raw=raw))
        return mid

    P, S = PERSONAL, STUDIO

    # --- Family thread: Riley → Sam → Riley (newest unread) ------------
    m1 = add(P, "INBOX", "Riley Finch", "riley@thefinches.org",
             "Cabin weekend — the 29th?", 4, 19, "personal",
             body="Hey you,\n\nThe forecast for the 29th looks perfect. Want to grab the cabin "
                  "before someone else books it? Jo can bring the canoe if we take the rack.\n\n"
                  "Also we still owe Gran a call about Labor Day.\n\nR")
    m2 = add(P, "Sent", "Sam Finch", P["addr"],
             "Re: Cabin weekend — the 29th?", 4, 21, "personal",
             to=("Riley Finch", "riley@thefinches.org"), refs=[m1],
             body="Booked it! Friday through Sunday. I'll do the food run Thursday.\n\n"
                  "Calling Gran tomorrow — adding it to the list so I actually do it.\n\nS")
    add(P, "INBOX", "Riley Finch", "riley@thefinches.org",
        "Re: Cabin weekend — the 29th?", 3, 8, "personal", read=False, refs=[m1, m2],
        body="You're the best. Jo says bring the star chart — apparently there's a meteor "
             "shower Saturday night.\n\nR")

    add(P, "INBOX", "Jo Finch", "jo@thefinches.org",
        "that pasta recipe you asked about", 8, 17, "personal",
        body="Finally wrote it down — attached-ish (it's below, I'm not a PDF person).\n\n"
             "Brown the butter FIRST. Everything else is negotiable.\n\n"
             "1 lb rigatoni, 4 tbsp butter, sage, lemon, parm, black pepper forever.\n\nJo")
    g1 = add(P, "INBOX", "Marguerite Finch", "marguerite@thefinches.org",
             "Labor day — who's coming?", 6, 10, "personal",
             body="Dear ones,\n\nI'm doing the big table on the porch this year. Tell me who's "
                  "coming by Friday so I know how much corn to buy.\n\nLove,\nGran")
    g2 = add(P, "Sent", "Sam Finch", P["addr"], "Re: Labor day — who's coming?",
             5, 18, "personal", to=("Marguerite Finch", "marguerite@thefinches.org"), refs=[g1],
             body="We're three! And we'll bring the big salad and the folding chairs.\n\nSam")
    add(P, "INBOX", "Marguerite Finch", "marguerite@thefinches.org",
        "Re: Labor day — who's coming?", 4, 9, "personal", refs=[g1, g2],
        body="Perfect — that makes eleven. Corn math complete.\n\nLove,\nGran")
    add(P, "INBOX", "Marguerite Finch", "marguerite@thefinches.org",
        "The garden this morning", 5, 8, "personal",
        body="Couldn't help myself — the zinnias finally went off all at once. Photo from "
             "the back steps with my coffee.\n\nLove,\nGran",
        attach=[("garden-morning.png", img_garden_morning())])

    d1 = add(P, "INBOX", "Dana Okafor", "dana@quietharbor.org",
             "Saturday ride — new gravel loop", 1, 7, "personal",
             body="Found a 28-mile loop past the old grain elevator — barely any traffic and a "
                  "bakery at mile 20, which is the correct place for a bakery.\n\n"
                  "Rolling at 8 from my place. In?\n\nD")
    d2 = add(P, "Sent", "Sam Finch", P["addr"], "Re: Saturday ride — new gravel loop",
             1, 9, "personal", to=("Dana Okafor", "dana@quietharbor.org"), refs=[d1],
             body="In. A bakery at mile 20 is elite route design.\n\nS")
    add(P, "INBOX", "Dana Okafor", "dana@quietharbor.org",
        "Re: Saturday ride — new gravel loop", 0, 12, "personal", read=False, refs=[d1, d2],
        body="Excellent. Pumping tires tonight — see you at 8 sharp.\n\nD")

    # --- Poker night thread ---------------------------------------------
    k1 = add(P, "INBOX", "Marcus Webb", "marcus@lampline.net",
             "Poker night → Friday instead?", 7, 12, "personal",
             body="Gang — Thursday's out for me (kid recital). Any objection to Friday, "
                  "same time, my place?\n\nM")
    k2 = add(P, "Sent", "Sam Finch", P["addr"], "Re: Poker night → Friday instead?",
             7, 13, "personal", to=("Marcus Webb", "marcus@lampline.net"), refs=[k1],
             body="Friday works. I'll bring the good chips — both kinds.\n\nS")
    add(P, "INBOX", "Marcus Webb", "marcus@lampline.net",
        "Re: Poker night → Friday instead?", 6, 19, "personal", refs=[k1, k2],
        body="Both kinds confirmed. Friday it is — 7:30.\n\nM")

    # --- Riley photo thread (inline images) ------------------------------
    p1 = add(P, "INBOX", "Riley Finch", "riley@thefinches.org",
             "Weekend photos — the loon came back", 2, 18, "personal",
             images=[("lake-sunset", img_sunset_lake()), ("meteor-sky", img_meteor_sky())],
             html=photo_html(
                 "Finally pulled these off the good camera. Sunset from the point on "
                 "Saturday — and then the sky REALLY showed off after dark.",
                 ["lake-sunset", "meteor-sky"],
                 "Jo counted nine meteors before falling asleep in the big chair. "
                 "The loon showed up at dawn, same spot as July."))
    p2 = add(P, "Sent", "Sam Finch", P["addr"], "Re: Weekend photos — the loon came back",
             2, 20, "personal", to=("Riley Finch", "riley@thefinches.org"), refs=[p1],
             body="Okay the sunset one is getting framed. That's not a question.\n\nS")
    add(P, "INBOX", "Riley Finch", "riley@thefinches.org",
        "Re: Weekend photos — the loon came back", 1, 8, "personal", read=False,
        refs=[p1, p2],
        body="Jo wants a print for their room too — 8x10? I'll order both if you pick "
             "the paper.\n\nR")

    # --- School (Northfield) — the starred nest + workflow story -------
    school = [("Welcome back! First day is Tuesday, September 2", 12, 9,
               "Dear Northfield families,\n\nWe can't wait to see everyone on Tuesday the 2nd! "
               "Doors open at 8:15. Please review the updated drop-off map — the north lot is "
               "now buses only.\n\nWarmly,\nThe Northfield Office"),
              ("Picture day is Friday, September 12", 5, 14,
               "A reminder that picture day is Friday the 12th. Order forms went home this "
               "week; online orders close Thursday night.\n\nThe Northfield Office"),
              ("Fall conference sign-ups now open", 2, 11,
               "Conference sign-ups for October are open in the family portal. Slots go "
               "quickly the first week — grab yours early!\n\nThe Northfield Office"),
              ("Lunch menu — week of September 8", 0, 8,
               "Monday: tomato soup + grilled cheese\nTuesday: chicken and rice bowls\n"
               "Wednesday: pasta day\nThursday: tacos\nFriday: pizza (of course)\n\n"
               "The Northfield Kitchen"),
              # A taller capture window needs a fuller nest — the School list is
              # the saved-search screenshot in the README, and five rows left
              # dead space below the fold at higher resolutions.
              ("Early release this Wednesday — 1:15 dismissal", 1, 10,
               "A reminder that Wednesday the 17th is an early release day for staff "
               "development. Dismissal is at 1:15; aftercare runs as usual for families "
               "already enrolled.\n\nThe Northfield Office"),
              ("Volunteers needed: the fall book fair", 4, 13,
               "The book fair returns the week of the 29th and we need helpers for setup, "
               "the morning shifts, and the family night on Thursday. Two hours makes a "
               "real difference.\n\nThe Northfield Office"),
              ("Bus route 4 changes Monday", 6, 7,
               "Route 4 picks up eight minutes earlier starting Monday to ease the "
               "construction backup on Willow. Families on the route will get a card home "
               "this week with the new stop times.\n\nNorthfield Transportation"),
              ("Flu clinic consent forms due Friday", 8, 15,
               "The school flu clinic is Tuesday the 23rd. If you would like your child "
               "included, the consent form needs to be back by Friday — paper copies are in "
               "the office and the portal.\n\nThe Northfield Health Office"),
              ("September newsletter: what we are reading", 10, 11,
               "This month's newsletter is in the portal: the new library corner, a note "
               "from Mr. Okafor about the science wing, and the full calendar through "
               "October.\n\nWarmly,\nThe Northfield Office")]
    for i, (subj, days, hour, body) in enumerate(school):
        add(P, "INBOX", "Northfield School", "office@northfieldschool.org",
            subj, days, hour, "notification", body=body, read=days > 1, flagged=True)
    m_slip = add(P, "INBOX", "Ms. Alvarez", "alvarez@northfieldschool.org",
                 "Field trip permission slip — river center", 3, 15, "personal",
                 flagged=True, read=False,
                 body="Hi Sam,\n\nJust flagging that we still need Wren's permission slip for "
                      "the river center trip on the 19th. The form is in Friday's folder — or "
                      "just reply 'yes' to this and I'll mark it.\n\nMs. Alvarez")
    add(P, "Sent", "Sam Finch", P["addr"], "Re: Field trip permission slip — river center",
        3, 16, "personal", to=("Ms. Alvarez", "alvarez@northfieldschool.org"), refs=[m_slip],
        body="Yes! Consider this the slip. Paper copy in the folder Monday.\n\nThanks for the nudge,\nSam")

    # --- Book club -----------------------------------------------------
    add(P, "INBOX", "Sunday Book Club", "club@sundaybookclub.org",
        "September pick: \"The Lantern House\"", 7, 20, "personal",
        body="The votes are in — we're reading The Lantern House for September. We meet the "
             "21st at Priya's place. Snack signup in the usual sheet.\n\nHappy reading!")
    add(P, "INBOX", "Sunday Book Club", "club@sundaybookclub.org",
        "Reminder: meeting moved to 7pm", 1, 12, "personal", read=False,
        body="Quick note — Sunday's meeting is 7pm now (Priya's kiddo has a recital). Same "
             "place, same snacks.\n")

    # --- Receipts (HTML) ----------------------------------------------
    add(P, "INBOX", "Birch & Bramble Books", "orders@birchandbramble.com",
        "Your order is confirmed (#48213)", 2, 13, "receipt",
        html=receipt_html("Birch & Bramble Books",
                          [("The Lantern House (paperback)", "17.00"),
                           ("Field Guide to Backyard Birds", "24.50")],
                          "41.50", "#48213"))
    add(P, "INBOX", "Perch Coffee", "receipts@perchcoffee.co",
        "Receipt — Perch Coffee on 4th", 1, 8, "receipt", minute=42,
        html=receipt_html("Perch Coffee",
                          [("Cortado", "4.75"), ("Morning bun", "5.25")],
                          "10.00", "#9187"))
    add(P, "INBOX", "Hardware Hut", "no-reply@hardwarehut.com",
        "Order confirmed: cabin supplies", 4, 12, "receipt",
        html=receipt_html("Hardware Hut",
                          [("Bungee cords (6-pack)", "12.99"),
                           ("LED lantern", "29.99"), ("Firestarter bundle", "8.49")],
                          "51.47", "#H-77120"))
    add(P, "INBOX", "Streamly", "billing@streamly.tv",
        "Your Streamly renewal receipt", 9, 6, "receipt",
        html=receipt_html("Streamly", [("Streamly Premium — monthly", "11.99")],
                          "11.99", "#S-2026-0810"))

    # --- Notifications -------------------------------------------------
    add(P, "INBOX", "SwiftParcel", "tracking@swiftparcel.co",
        "Out for delivery: Birch & Bramble order", 0, 9, "notification", read=False,
        body="Your package from Birch & Bramble Books is out for delivery and should arrive "
             "today by 8pm.\n\nTracking: SP-4821-3391")
    add(P, "INBOX", "SwiftParcel", "tracking@swiftparcel.co",
        "Delivered: Hardware Hut order", 3, 16, "notification",
        body="Your package from Hardware Hut was delivered. Photo confirmation is available "
             "for 30 days.\n\nTracking: SP-7712-0018")
    add(P, "INBOX", "Northfield Library", "library@northfieldlibrary.org",
        "2 items due Saturday", 2, 9, "notification",
        body="The following items are due Saturday:\n\n- Braiding Sweetgrass\n- The Overstory\n\n"
             "Renew online anytime before close.")
    add(P, "INBOX", "City Power & Light", "alerts@citypower.utility",
        "Your September statement is ready", 5, 7, "notification",
        body="Your statement for the billing period ending September 1 is ready: $84.12, "
             "due September 22. Autopay is ON.")

    # --- Security ------------------------------------------------------
    add(P, "INBOX", "Hoot", "no-reply@accounts.hoot.social",
        "Your Hoot sign-in code is 481 227", 1, 21, "security",
        body="Your sign-in code is 481 227. It expires in 10 minutes.\n\nIf you didn't "
             "request this, you can ignore this email.")
    add(P, "INBOX", "Perch Coffee", "accounts@perchcoffee.co",
        "Confirm your new device", 6, 12, "security",
        body="A new device signed in to your rewards account. If this was you, no action "
             "needed. If not, reset your password.")

    # --- Travel --------------------------------------------------------
    add(P, "INBOX", "Meadowlark Air", "reservations@meadowlarkair.com",
        "Confirmed: MSP → PDX, Oct 9 (conf. MLK4QT)", 10, 11, "travel", flagged=True,
        body="You're booked!\n\nMeadowlark Air 214\nMSP 9:05am → PDX 11:10am, Oct 9\n"
             "Seat 14A · 1 checked bag\n\nConfirmation: MLK4QT")
    add(P, "INBOX", "The Wren Hotel", "stay@thewrenhotel.com",
        "Reservation confirmed — Oct 9–12", 10, 12, "travel",
        body="We look forward to hosting you October 9–12 (3 nights, king room, "
             "late checkout noted). Confirmation W-88712.")

    # --- Calendar ------------------------------------------------------
    add(P, "INBOX", "Gathering", "invites@gathering.app",
        "Invitation: Neighborhood potluck — Sat, Sept 13, 5pm", 4, 10, "calendar",
        body="Dana Okafor invited you to Neighborhood potluck.\n\nSaturday, September 13, "
             "5:00–8:00pm — Pocket park on 4th.\n\nRSVP in Gathering.")

    # --- Promotions ----------------------------------------------------
    promos = [("Birch & Bramble Books", "hello@birchandbramble.com",
               "Fall reading sale — 20% off staff picks", 3, 10),
              ("Hardware Hut", "deals@hardwarehut.com",
               "Last weekend for the grill clearance", 6, 9),
              ("Perch Coffee", "news@perchcoffee.co",
               "The cardamom latte is BACK", 2, 7),
              ("Streamly", "offers@streamly.tv",
               "3 months of Streamly Kids, on us", 8, 15),
              ("Meadowlark Air", "deals@meadowlarkair.com",
               "Fall fares from $79 one-way", 12, 8)]
    for name, addr, subj, days, hour in promos:
        add(P, "INBOX", name, addr, subj, days, hour, "promotion",
            body=f"{subj}.\n\nThis week only — see what's new in the shop.\n",
            list_unsub=f"https://example.com/unsub/{demo_uuid()[:8]}")

    # --- Synthetic newsletter ------------------------------------------
    for days in (0, 7, 14):
        add(P, "INBOX", "The Sunday Slow Read", "editor@slowread.email",
            f"The Slow Read — three good things ({time.strftime('%b %d', time.localtime(now - days*86400))})",
            days, 7, "newsletter", read=days > 0, minute=30,
            body="Good morning.\n\nThree things worth your time this week:\n\n"
                 "1. A profile of the last lighthouse keeper on Lake Superior.\n"
                 "2. Why every city suddenly wants a night mayor.\n"
                 "3. The physics of skipping stones, finally settled.\n\n"
                 "See you next Sunday.\n",
            list_unsub="https://example.com/unsub/slowread")

    # --- Archived + Junk + Trash so no folder looks empty ---------------
    add(P, "Archive", "Riley Finch", "riley@thefinches.org",
        "July cabin photos", 24, 19, "personal",
        body="Finally pulled the photos off the good camera — the loon one is a framer.\n\nR")
    add(P, "Archive", "City Power & Light", "alerts@citypower.utility",
        "Your August statement is ready", 35, 7, "notification",
        body="Your statement for the billing period ending August 1 is ready: $91.40.")
    add(P, "Archive", "Northfield School", "office@northfieldschool.org",
        "Summer office hours", 40, 10, "notification", flagged=True,
        body="A reminder that the office keeps summer hours (9–1) through August 22.")
    add(P, "Junk", "Prize Desk", "winner@luckydraw-intl.example",
        "FINAL NOTICE: unclaimed reward #55-A", 2, 4, None,
        body="You have ONE unclaimed reward. Act now.")
    add(P, "Junk", "Crypto Signals", "vip@moonsignals.example",
        "10x gains — invite only", 5, 3, None,
        body="Our members saw 10x last week. Join before midnight.")
    add(P, "Trash", "Streamly", "offers@streamly.tv",
        "We miss you! Come back for 50% off", 15, 11, None,
        body="Your watchlist misses you.")

    # --- Studio account -------------------------------------------------
    c1 = add(S, "INBOX", "Mia Torres", "mia@clearcreekpottery.com",
             "Website refresh — kickoff this week?", 1, 9, "personal", read=False,
             body="Hi Sam,\n\nWe're ready to start the shop refresh whenever you are. "
                  "Wednesday or Thursday work for a kickoff call?\n\nMia")
    add(S, "Sent", "Sam Finch | Little Wing Studio", S["addr"],
        "Re: Website refresh — kickoff this week?", 1, 10, "personal",
        to=("Mia Torres", "mia@clearcreekpottery.com"), refs=[c1],
        body="Thursday at 10 works great — calendar invite coming your way.\n\nSam")
    mb1 = add(S, "INBOX", "Mia Torres", "mia@clearcreekpottery.com",
              "Moodboard v1 — shop refresh palette", 3, 10, "personal",
              body="First pass at the palette — leaning warm clay + sage, with charcoal "
                   "for type. Rough words: earthy, calm, a little sun-baked. Tear it "
                   "apart!\n\nMia")
    mb2 = add(S, "Sent", "Sam Finch | Little Wing Studio", S["addr"],
              "Re: Moodboard v1 — shop refresh palette", 3, 12, "personal",
              to=("Mia Torres", "mia@clearcreekpottery.com"), refs=[mb1],
              body="Direction is right. Two notes: the blue feels borrowed from someone "
                   "else's brand, and I'd push the cream warmer so the pots pop against "
                   "it. Round two?\n\nSam")
    add(S, "INBOX", "Mia Torres", "mia@clearcreekpottery.com",
        "Moodboard v2 — warmer, bluer-less", 0, 11, "personal", read=False,
        refs=[mb1, mb2],
        images=[("moodboard", img_moodboard())],
        html=photo_html(
            "Round two — dropped the blue to a dustier slate and warmed the cream "
            "like you asked. Swatches below, straight from the studio wall:",
            ["moodboard"],
            "If this lands I'll build the type samples on top of it this week."))

    add(S, "INBOX", "Sofia Reyes", "sofia@juniperevents.co",
        "Invoice #2041 paid — thank you!", 3, 14, "personal",
        body="Payment for invoice #2041 went out this morning. Thanks for the quick "
             "turnaround on the signage files!\n\nSofia")
    add(S, "INBOX", "NamePerch", "domains@nameperch.com",
        "littlewing.studio renews in 30 days", 5, 6, "notification",
        body="Your domain littlewing.studio renews automatically on September 30 "
             "($34/yr). No action needed.")
    add(S, "INBOX", "PrintJoy", "orders@printjoy.example",
        "Proof approved — job #8817 is printing", 2, 11, "notification",
        body="Your proof for job #8817 (Clear Creek postcards, qty 500) was approved "
             "and is now printing. Ships Friday.")
    add(S, "INBOX", "PrintJoy", "billing@printjoy.example",
        "Receipt: job #8817", 2, 11, "receipt", minute=58,
        html=receipt_html("PrintJoy", [("Postcards 5x7, qty 500", "129.00"),
                                       ("Rush proof", "15.00")], "144.00", "#8817"))
    add(S, "INBOX", "Studio Practice", "letters@studiopractice.email",
        "On pricing your first big client", 4, 8, "newsletter",
        body="This week: the three pricing mistakes every new studio makes, and the "
             "email template that fixes two of them.\n",
        list_unsub="https://example.com/unsub/studiopractice")

    # --- 30-day backfill: rotating machine mail so the list scrolls like a
    # lived-in inbox (all read, all older than the hand-written stories above).
    rotation = [
        ("Perch Coffee", "news@perchcoffee.co", "promotion",
         ["Double stars this weekend", "New single-origin just dropped",
          "Your punch card is one away", "Meet our fall menu"]),
        ("Birch & Bramble Books", "hello@birchandbramble.com", "promotion",
         ["New arrivals we can't shut up about", "Signed editions just landed",
          "Staff pick: this month's sleeper hit"]),
        ("Hardware Hut", "deals@hardwarehut.com", "promotion",
         ["Weekend project ideas (and the tools for them)", "Clearance corner refreshed"]),
        ("SwiftParcel", "tracking@swiftparcel.co", "notification",
         ["Shipped: your order is on the way", "Delivery scheduled for tomorrow"]),
        ("City Power & Light", "alerts@citypower.utility", "notification",
         ["Planned maintenance in your area", "Energy-saver tip of the week"]),
        ("Hoot", "digest@hoot.social", "notification",
         ["3 new followers this week", "Your week on Hoot, summarized"]),
        ("The Sunday Slow Read", "editor@slowread.email", "newsletter",
         ["Weekday extra: one great read", "From the archive: a favorite"]),
        ("Streamly", "whatsnew@streamly.tv", "newsletter",
         ["New this week on Streamly", "Because you watched: fresh picks"]),
        ("Northfield Library", "library@northfieldlibrary.org", "notification",
         ["Your hold is ready for pickup", "New titles in your saved genres"]),
        ("Gathering", "digest@gathering.app", "notification",
         ["2 events near you this weekend", "Your groups were busy this week"]),
    ]
    for day in range(2, 31):
        for _ in range(rng.choice((1, 1, 2, 2, 3))):
            name, addr, kind, subjects = rotation[rng.randrange(len(rotation))]
            subj = subjects[rng.randrange(len(subjects))]
            stamp = time.strftime("%b %d", time.localtime(now - day * 86400))
            add(P, "INBOX", name, addr, f"{subj} · {stamp}", day, rng.randrange(7, 20), kind,
                body=f"{subj}.\n\nThe details are inside — see you there.\n",
                list_unsub=(f"https://example.com/unsub/{demo_uuid()[:8]}"
                            if kind == "promotion" else None))

    return msgs


# ------------------------------------------------- real-newsletter port

def port_real_newsletters(helpers, real_config, now):
    """Sanitize a few real Medium/NYT newsletters into the demo timeline.

    Returns message dicts like build_corpus's. Silently returns [] when the
    real store or the messages aren't there.
    """
    if not real_config or not os.path.exists(real_config):
        return []
    real_cfg_dir = os.path.dirname(real_config)
    real_addrs, real_names = [], ["Matt Blum"]
    try:
        with open(os.path.join(real_cfg_dir, "config.json")) as f:
            for a in json.load(f).get("accounts", []):
                real_addrs.append(a.get("address", ""))
                if a.get("fromName"):
                    real_names.append(a["fromName"])
    except Exception:
        pass
    real_addrs = [a for a in set(real_addrs) if a]

    def files_for(query, limit):
        try:
            out = subprocess.run(
                [os.path.join(helpers, "notmuch"), "search", "--output=files",
                 "--sort=newest-first", f"--limit={limit}", query],
                env={**os.environ, "NOTMUCH_CONFIG": real_config},
                capture_output=True, text=True, timeout=30)
            return [p for p in out.stdout.splitlines() if p.strip()]
        except Exception:
            return []

    KEEP = {"from", "subject", "mime-version", "content-type",
            "content-transfer-encoding"}
    ported, seen_subjects, n = [], set(), 0
    sources = (files_for("from:noreply@medium.com", 6)[:4]
               + files_for("from:nytdirect@nytimes.com", 4)[:3])
    for path in sources:
        try:
            with open(path, "rb") as f:
                msg = email.message_from_bytes(f.read())
            subj = str(msg.get("Subject", ""))
            if not subj or subj in seen_subjects:
                continue
            seen_subjects.add(subj)
            for h in list(msg.keys()):
                if h.lower() not in KEEP:
                    del msg[h]
            n += 1
            mid = f"demo-port-{n:02d}@vireodemo.com"
            days = n - 1
            lt = time.localtime(now - days * 86400)
            ts = time.mktime((lt.tm_year, lt.tm_mon, lt.tm_mday, 6, 45 + n, 0, 0, 0, -1))
            msg["To"] = f'{PERSONAL["name"]} <{PERSONAL["addr"]}>'
            msg["Date"] = formatdate(ts)
            msg["Message-ID"] = f"<{mid}>"
            for part in msg.walk():
                if part.get_content_maintype() != "text":
                    continue
                payload = part.get_payload(decode=True)
                if not payload:
                    continue
                charset = part.get_content_charset() or "utf-8"
                text = payload.decode(charset, errors="replace")
                for a in real_addrs:
                    text = text.replace(a, PERSONAL["addr"])
                for name in real_names:
                    text = text.replace(name, PERSONAL["name"])
                del part["Content-Transfer-Encoding"]
                part.set_param("charset", "utf-8")
                part.set_payload(base64.b64encode(text.encode("utf-8")).decode("ascii"))
                part["Content-Transfer-Encoding"] = "base64"
            folder = "Medium" if n > 2 and "medium" in str(msg.get("From", "")).lower() else "INBOX"
            ported.append(dict(acct=PERSONAL, folder=folder, kind="newsletter",
                               read=days > 0, flagged=False, ts=ts, mid=mid,
                               raw=msg.as_bytes()))
        except Exception as e:
            print(f"  (skipping one real newsletter: {e})", file=sys.stderr)
    return ported


# ------------------------------------------------------------- seeding

def seed_imap(port, msgs):
    folders = {}
    for m in msgs:
        folders.setdefault(m["acct"]["addr"], set()).add(m["folder"])
    for acct in (PERSONAL, STUDIO):
        conn = imaplib.IMAP4("127.0.0.1", port)
        conn.login(acct["addr"], DEMO_PASSWORD)
        wanted = folders.get(acct["addr"], set()) | {"Archive", "Sent", "Drafts", "Trash", "Junk"}
        for f in sorted(wanted - {"INBOX"}):
            conn.create(f)
        for m in msgs:
            if m["acct"] is not acct:
                continue
            flags = []
            if m["read"]:
                flags.append(r"\Seen")
            if m["flagged"]:
                flags.append(r"\Flagged")
            ok, _ = conn.append(m["folder"], "(" + " ".join(flags) + ")" if flags else None,
                                imaplib.Time2Internaldate(m["ts"]), m["raw"])
            if ok != "OK":
                raise SystemExit(f"APPEND failed for {m['mid']} → {m['folder']}")
        conn.logout()
        print(f"  seeded {sum(1 for m in msgs if m['acct'] is acct)} messages for {acct['addr']}")


# ------------------------------------------------------ config writing

def nest(name, icon, color, domains=None, addrs=None, group=None):
    terms, chips = [], []
    for d in domains or []:
        terms.append(ci_regex(d))
        chips.append({"field": "from", "id": demo_uuid(), "negated": False, "value": f"*@{d}"})
    for a in addrs or []:
        terms.append(f"from:{a}")
        chips.append({"field": "from", "id": demo_uuid(), "negated": False, "value": a})
    entry = {"chips": chips, "color": color, "groupOps": {}, "icon": icon,
             "inboxOnly": False, "name": name, "notify": False,
             "query": terms[0] if len(terms) == 1 else "(" + " or ".join(terms) + ")",
             "text": "", "uuid": demo_uuid()}
    if group:
        entry["group"] = group
    return entry


def write_data_dir(demo_dir, port, msgs):
    os.makedirs(demo_dir, exist_ok=True)
    school_q = ci_regex("northfieldschool.org")
    apple_id = demo_uuid()
    config = {
        "accounts": [
            {"address": a["addr"], "authMethod": "password", "displayName": a["display"],
             "fromName": a["fromName"], "keychainService": "Vireo", "maildir": a["maildir"],
             "server": "Vireo Demo", "username": a["addr"]}
            for a in (PERSONAL, STUDIO)
        ],
        "defaultAccount": PERSONAL["addr"],
        "servers": [{"name": "Vireo Demo", "imapHost": "127.0.0.1", "imapPort": port,
                     "imapTLSType": "None", "smtpHost": "127.0.0.1", "smtpPort": 1587,
                     "smtpTLSType": "STARTTLS"}],
        "groups": [
            {"accounts": [PERSONAL["addr"]], "color": "violet", "icon": "person", "name": "Personal"},
            {"accounts": [STUDIO["addr"]], "color": "green", "icon": "building", "name": "Studio"},
        ],
        "nestGroups": [],
        "savedSearches": [
            nest("School", "graduationcap", "teal", domains=["northfieldschool.org"]),
            nest("Family", "person.3", "amber", domains=["thefinches.org"]),
            nest("Book Club", "books.vertical", "raspberry", addrs=["club@sundaybookclub.org"]),
        ],
        "workflows": [
            {"actions": [{"type": "flag"}],
             "chips": [{"field": "from", "id": demo_uuid(), "negated": False,
                        "value": "*@northfieldschool.org"}],
             "condition": school_q, "enabled": True, "id": demo_uuid(),
             "name": "Star school mail", "source": "user", "trigger": "messageReceived"},
            {"actions": [{"folder": "Medium", "type": "move"}],
             "condition": "from:*medium.com", "enabled": True, "id": demo_uuid(),
             "name": "File Medium", "source": "mcp", "trigger": "messageReceived"},
            {"actions": [{"priority": "standard", "type": "notify"}],
             "chips": [{"field": "from", "id": demo_uuid(), "negated": False,
                        "value": "riley@thefinches.org"}],
             "condition": "from:riley@thefinches.org", "enabled": True, "id": demo_uuid(),
             "name": "Message from Riley", "source": "user", "trigger": "messageReceived"},
        ],
        "llm": {"enabled": True, "backend": "appleIntelligence", "baseURL": "", "model": "",
                "mode": "confirmFirst", "summaries": False, "spamDetection": False,
                "styleLearning": False, "defaultProviderID": apple_id,
                "providers": [{"baseURL": "", "id": apple_id, "kind": "appleIntelligence",
                               "model": "", "name": "Apple Intelligence"}]},
        "mcp": {"enabled": False, "port": 8766, "requireAuth": False},
        "pipelines": [],
        "authorizedWebhookHosts": [],
        "signatures": [],
        "templates": [],
        "templateFolderOrder": [],
        "diagnostics": {"enabled": False, "invasive": False},
    }
    with open(os.path.join(demo_dir, "config.json"), "w") as f:
        json.dump(config, f, indent=2, sort_keys=True)

    with open(os.path.join(demo_dir, "notmuch-config"), "w") as f:
        f.write(f"""[database]
path={demo_dir}/Mail

[user]
name={PERSONAL['name']}
primary_email={PERSONAL['addr']}

[new]
tags=unread;inbox;vireo::fresh;
ignore=

[search]
exclude_tags=deleted;spam;

[maildir]
synchronize_flags=true

[show]
extra_headers=
""")

    tokens = os.path.join(demo_dir, "tokens")
    os.makedirs(tokens, exist_ok=True)
    blocks = []
    for a in (PERSONAL, STUDIO):
        tok = os.path.join(tokens, f"{a['maildir']}.token")
        with open(tok, "w") as f:
            f.write(DEMO_PASSWORD)
        os.chmod(tok, 0o600)
        d = f"{demo_dir}/Mail/{a['maildir']}"
        os.makedirs(d, exist_ok=True)
        blocks.append(f"""IMAPAccount {a['maildir']}
Host 127.0.0.1
Port {port}
User {a['addr']}
PassCmd "cat '{tok}'"
TLSType None
AuthMechs LOGIN

IMAPStore {a['maildir']}-remote
Account {a['maildir']}

MaildirStore {a['maildir']}-local
Path {d}/
Inbox {d}/INBOX
SubFolders Verbatim

Channel {a['maildir']}
Far :{a['maildir']}-remote:
Near :{a['maildir']}-local:
Patterns "*" "![Gmail]/Important" "![Gmail]/Starred" "!Vault*"
Create Both
SyncState *
Sync Pull Push New Gone Flags
Expunge Near
""")
    with open(os.path.join(demo_dir, "mbsyncrc"), "w") as f:
        f.write("# Bootstrap mbsyncrc for the demo profile — the app regenerates this.\n\n"
                + "\n".join(blocks))

    inboxes = " or ".join(f"folder:{a['maildir']}/INBOX" for a in (PERSONAL, STUDIO))
    with open(os.path.join(demo_dir, "tags.batch"), "w") as f:
        for m in msgs:
            if m["kind"]:
                f.write(f"+kind/{m['kind']} -- id:{m['mid']}\n")
        f.write(f"-inbox -- not ({inboxes})\n")
        f.write("-vireo::fresh -- tag:vireo::fresh\n")
    print(f"  wrote config.json, notmuch-config, mbsyncrc, tokens, tags.batch → {demo_dir}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--demo-dir", required=True)
    ap.add_argument("--port", type=int, default=11143)
    ap.add_argument("--helpers", default="/Applications/Vireo.app/Contents/Helpers")
    ap.add_argument("--real-notmuch-config",
                    default=os.path.expanduser("~/Library/Application Support/Vireo/notmuch-config"))
    ap.add_argument("--skip-real", action="store_true",
                    help="don't port sanitized real newsletters")
    args = ap.parse_args()

    now = time.time()
    msgs = build_corpus(now)
    if not args.skip_real:
        ported = port_real_newsletters(args.helpers, args.real_notmuch_config, now)
        print(f"  ported {len(ported)} sanitized real newsletter(s)")
        msgs += ported
    seed_imap(args.port, msgs)
    write_data_dir(os.path.expanduser(args.demo_dir), args.port, msgs)
    print(f"  total corpus: {len(msgs)} messages")


if __name__ == "__main__":
    main()
