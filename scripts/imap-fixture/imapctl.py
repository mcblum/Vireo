#!/usr/bin/env python3
"""Vireo IMAP fixture controller — stdlib-only (imaplib) helper the harness and
the integration tests shell out to for seeding and server-side assertions.

Talks plaintext IMAP to the dockerized Dovecot on localhost (see
scripts/integration-test.sh). Defaults match the fixture; override with
VIREO_FIXTURE_HOST / VIREO_FIXTURE_PORT / VIREO_FIXTURE_USER / VIREO_FIXTURE_PASS.

Commands (all print plain text, exit non-zero on failure):
  ping                                  server answers with an IMAP greeting
  seed                                  create standard folders + fixture corpus (idempotent)
  list                                  mailbox names, one per line
  lsub                                  subscribed mailbox names, one per line
  create <mailbox> / delete <mailbox>
  count <mailbox>                       message count
  uid-count <mailbox> <message-id>      how many messages carry that Message-ID
  flags <mailbox> <message-id>          IMAP flags of the first match
  body <mailbox> <message-id>           RFC822 text of the first match
  append <mailbox> <message-id> <subject> [--body TEXT] [--flags FLAGS] [--attachment]
  bulk <mailbox> <prefix> <count>         append N messages over one connection
  count-id <mailbox> <substring>          count messages whose Message-ID contains this
  store <mailbox> <message-id> <+FLAGS|-FLAGS> <flag>
"""
import argparse
import email.utils
import imaplib
import os
import sys

HOST = os.environ.get("VIREO_FIXTURE_HOST", "127.0.0.1")
PORT = int(os.environ.get("VIREO_FIXTURE_PORT", "10143"))
USER = os.environ.get("VIREO_FIXTURE_USER", "vireo")
PASS = os.environ.get("VIREO_FIXTURE_PASS", "vireopass")

# Deterministic corpus: stable Message-IDs, subjects, flags, and dates so the
# tests can assert exact content. fixture-inbox-2 is pre-read (\Seen) and
# fixture-inbox-3 is flagged and carries an attachment (multipart/mixed).
SEED = [
    ("INBOX", "fixture-inbox-1@vireo.test", "Welcome to the fixture", "", False,
     "The first unread message in the fixture INBOX.\n"),
    ("INBOX", "fixture-inbox-2@vireo.test", "Already read", r"\Seen", False,
     "This message arrives with the Seen flag set.\n"),
    ("INBOX", "fixture-inbox-3@vireo.test", "Attachment inside", r"\Flagged", True,
     "This message carries a text attachment.\n"),
    ("Archive", "fixture-archive-1@vireo.test", "Archived note", r"\Seen", False,
     "Lives in Archive, must NOT keep the inbox tag after hygiene.\n"),
    ("Lists", "fixture-lists-1@vireo.test", "Newsletter #42", "", False,
     "A list message outside the INBOX.\n"),
]

# Folders every test relies on. Sent/Drafts/Trash exist so IMAPClient's
# auto-detection (LIST + exact-name match) resolves deterministically.
FOLDERS = ["Archive", "Lists", "Drafts", "Sent", "Trash"]


def connect():
    conn = imaplib.IMAP4(HOST, PORT)
    conn.login(USER, PASS)
    return conn


def rfc822(message_id, subject, body, attachment=False, sender=None, date=None):
    # Default is the fixed corpus date. The E2E suite passes "now" — the
    # assistant only scans mail from the last 30 days, so arrival-pipeline
    # tests need a current Date header.
    if date == "now":
        date = email.utils.formatdate(usegmt=True)
    date = date or "Tue, 03 Jun 2025 09:00:00 +0000"
    sender = sender or "Fixture Sender <sender@vireo.test>"
    if not attachment:
        return (
            f"From: {sender}\r\n"
            f"To: vireo@vireo.test\r\n"
            f"Subject: {subject}\r\n"
            f"Date: {date}\r\n"
            f"Message-ID: <{message_id}>\r\n"
            f"MIME-Version: 1.0\r\n"
            f"Content-Type: text/plain; charset=utf-8\r\n"
            f"\r\n{body}"
        ).encode()
    boundary = "vireo-fixture-boundary"
    return (
        f"From: {sender}\r\n"
        f"To: vireo@vireo.test\r\n"
        f"Subject: {subject}\r\n"
        f"Date: {date}\r\n"
        f"Message-ID: <{message_id}>\r\n"
        f"MIME-Version: 1.0\r\n"
        f"Content-Type: multipart/mixed; boundary=\"{boundary}\"\r\n"
        f"\r\n--{boundary}\r\n"
        f"Content-Type: text/plain; charset=utf-8\r\n"
        f"\r\n{body}\r\n"
        f"--{boundary}\r\n"
        f"Content-Type: text/plain; name=\"notes.txt\"\r\n"
        f"Content-Disposition: attachment; filename=\"notes.txt\"\r\n"
        f"\r\nfixture attachment payload\r\n"
        f"--{boundary}--\r\n"
    ).encode()


def uids_for(conn, mailbox, message_id):
    typ, _ = conn.select(f'"{mailbox}"')
    if typ != "OK":
        raise SystemExit(f"cannot SELECT {mailbox}")
    typ, data = conn.uid("SEARCH", "HEADER", "Message-ID", f'"<{message_id}>"')
    if typ != "OK":
        raise SystemExit(f"UID SEARCH failed in {mailbox}")
    return [u for u in data[0].decode().split() if u]


def mailbox_names(lines):
    names = []
    for raw in lines or []:
        if raw is None:
            continue
        line = raw.decode() if isinstance(raw, bytes) else str(raw)
        # `(\Flags) "/" name` — name is the last field, possibly quoted.
        name = line.rsplit(' "/" ', 1)[-1].strip()
        names.append(name.strip('"'))
    return names


def cmd_ping(_args):
    imaplib.IMAP4(HOST, PORT).logout()
    print("ok")


def cmd_seed(_args):
    conn = connect()
    for folder in FOLDERS:
        conn.create(f'"{folder}"')          # tolerates ALREADYEXISTS
        conn.subscribe(f'"{folder}"')
    conn.subscribe("INBOX")
    for mailbox, mid, subject, flags, attach, body in SEED:
        if uids_for(conn, mailbox, mid):
            continue                        # idempotent re-seed
        conn.append(f'"{mailbox}"', flags or None, None,
                    rfc822(mid, subject, body, attachment=attach))
    conn.logout()
    print("seeded")


def cmd_list(_args):
    conn = connect()
    _, data = conn.list()
    print("\n".join(mailbox_names(data)))
    conn.logout()


def cmd_lsub(_args):
    conn = connect()
    _, data = conn.lsub()
    print("\n".join(mailbox_names(data)))
    conn.logout()


def cmd_create(args):
    conn = connect()
    typ, _ = conn.create(f'"{args.mailbox}"')
    conn.logout()
    if typ != "OK":
        raise SystemExit(f"CREATE {args.mailbox} failed")
    print("created")


def cmd_delete(args):
    conn = connect()
    typ, _ = conn.delete(f'"{args.mailbox}"')
    conn.logout()
    if typ != "OK":
        raise SystemExit(f"DELETE {args.mailbox} failed")
    print("deleted")


def cmd_count(args):
    conn = connect()
    typ, data = conn.select(f'"{args.mailbox}"')
    conn.logout()
    if typ != "OK":
        raise SystemExit(f"cannot SELECT {args.mailbox}")
    print(int(data[0]))


def cmd_uid_count(args):
    conn = connect()
    print(len(uids_for(conn, args.mailbox, args.message_id)))
    conn.logout()


def cmd_flags(args):
    conn = connect()
    uids = uids_for(conn, args.mailbox, args.message_id)
    if not uids:
        conn.logout()
        raise SystemExit("no match")
    _, data = conn.uid("FETCH", uids[0], "(FLAGS)")
    conn.logout()
    print((data[0] or b"").decode() if isinstance(data[0], bytes) else str(data[0]))


def cmd_body(args):
    conn = connect()
    uids = uids_for(conn, args.mailbox, args.message_id)
    if not uids:
        conn.logout()
        raise SystemExit("no match")
    _, data = conn.uid("FETCH", uids[0], "(BODY.PEEK[])")
    conn.logout()
    for part in data:
        if isinstance(part, tuple):
            sys.stdout.write(part[1].decode(errors="replace"))
            return
    raise SystemExit("no body returned")


def cmd_append(args):
    conn = connect()
    conn.create(f'"{args.mailbox}"')
    typ, _ = conn.append(f'"{args.mailbox}"', args.flags or None, None,
                         rfc822(args.message_id, args.subject, args.body + "\n",
                                attachment=args.attachment,
                                sender=args.sender, date=args.date))
    conn.logout()
    if typ != "OK":
        raise SystemExit("APPEND failed")
    print("appended")


def cmd_bulk(args):
    # Append N messages over ONE connection — the DR round-trip test seeds
    # thousands, and one connect/login per message (cmd_append) would dominate
    # its runtime. Message-IDs are <prefix>-<i>@vireo.test so cmd_purge's
    # substring match can wipe exactly this corpus later.
    conn = connect()
    conn.create(f'"{args.mailbox}"')
    for i in range(args.count):
        mid = f"{args.prefix}-{i}@vireo.test"
        typ, _ = conn.append(f'"{args.mailbox}"', None, None,
                             rfc822(mid, f"DR round-trip {i}", f"Body {i}.\n"))
        if typ != "OK":
            conn.logout()
            raise SystemExit(f"APPEND {i} failed")
    conn.logout()
    print(args.count)


def cmd_count_id(args):
    # How many messages carry a Message-ID CONTAINING the substring — the DR
    # round-trip's server-side assertion ("exactly N came back, no dupes").
    conn = connect()
    typ, _ = conn.select(f'"{args.mailbox}"', readonly=True)
    if typ != "OK":
        conn.logout()
        print("0")
        return
    typ, data = conn.uid("SEARCH", "HEADER", "Message-ID", f'"{args.substring}"')
    conn.logout()
    if typ != "OK":
        raise SystemExit(f"UID SEARCH failed in {args.mailbox}")
    print(len(data[0].split()) if data and data[0] else 0)


def cmd_purge(args):
    # Delete every message whose Message-ID CONTAINS the substring (IMAP HEADER
    # search is substring match). The E2E harness runs this at startup so one
    # run's seeded mail never leaks into the next — the fixture container is
    # shared across runs, hermeticity comes from cleanup + unique names.
    conn = connect()
    typ, _ = conn.select(f'"{args.mailbox}"')
    if typ != "OK":
        conn.logout()
        print("0")          # mailbox doesn't exist — nothing to purge
        return
    typ, data = conn.uid("SEARCH", "HEADER", "Message-ID", f'"{args.substring}"')
    if typ != "OK":
        conn.logout()
        raise SystemExit(f"UID SEARCH failed in {args.mailbox}")
    uids = data[0].split() if data and data[0] else []
    for uid in uids:
        conn.uid("STORE", uid, "+FLAGS", r"(\Deleted)")
    conn.expunge()
    conn.logout()
    print(len(uids))


def cmd_store(args):
    conn = connect()
    uids = uids_for(conn, args.mailbox, args.message_id)
    if not uids:
        conn.logout()
        raise SystemExit("no match")
    typ, _ = conn.uid("STORE", uids[0], args.op, f"({args.flag})")
    conn.expunge()
    conn.logout()
    if typ != "OK":
        raise SystemExit("STORE failed")
    print("stored")


def main():
    p = argparse.ArgumentParser(description=__doc__)
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("ping").set_defaults(fn=cmd_ping)
    sub.add_parser("seed").set_defaults(fn=cmd_seed)
    sub.add_parser("list").set_defaults(fn=cmd_list)
    sub.add_parser("lsub").set_defaults(fn=cmd_lsub)
    for name, fn in [("create", cmd_create), ("delete", cmd_delete), ("count", cmd_count)]:
        s = sub.add_parser(name)
        s.add_argument("mailbox")
        s.set_defaults(fn=fn)
    for name, fn in [("uid-count", cmd_uid_count), ("flags", cmd_flags), ("body", cmd_body)]:
        s = sub.add_parser(name)
        s.add_argument("mailbox")
        s.add_argument("message_id")
        s.set_defaults(fn=fn)
    s = sub.add_parser("append")
    s.add_argument("mailbox")
    s.add_argument("message_id")
    s.add_argument("subject")
    s.add_argument("--body", default="integration test message body")
    s.add_argument("--flags", default=None, help=r"e.g. '\Seen' or '\Seen \Flagged'")
    s.add_argument("--attachment", action="store_true")
    s.add_argument("--from", dest="sender", default=None,
                   help='sender header, e.g. "Deals <promo@deals.example>"')
    s.add_argument("--date", default=None,
                   help='Date header; "now" = current time (the assistant only scans recent mail)')
    s.set_defaults(fn=cmd_append)
    s = sub.add_parser("bulk")
    s.add_argument("mailbox")
    s.add_argument("prefix", help="Message-IDs become <prefix>-<i>@vireo.test")
    s.add_argument("count", type=int)
    s.set_defaults(fn=cmd_bulk)
    s = sub.add_parser("count-id")
    s.add_argument("mailbox")
    s.add_argument("substring", help="count messages whose Message-ID contains this")
    s.set_defaults(fn=cmd_count_id)
    s = sub.add_parser("purge")
    s.add_argument("mailbox")
    s.add_argument("substring", help="delete messages whose Message-ID contains this")
    s.set_defaults(fn=cmd_purge)
    s = sub.add_parser("store")
    s.add_argument("mailbox")
    s.add_argument("message_id")
    s.add_argument("op", choices=["+FLAGS", "-FLAGS"])
    s.add_argument("flag")
    s.set_defaults(fn=cmd_store)
    args = p.parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()
