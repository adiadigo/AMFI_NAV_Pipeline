#!/usr/bin/env python3
"""One-off backfill of AMFI's historical NAV into S3, one file per day.

Approach credit: captn3m0/historical-mf-data (MIT). Its fetch.sh showed that
AMFI's history report returns every fund for a single date when given only frmdt.

Each day becomes one S3 object, named by date plus a content fingerprint:
  raw/navhistory/YYYY/MM/DD/navhistory_YYYY-MM-DD_<sha256[:8]>.txt

Usage:
  python3 extractor/backfill_navhistory.py --days 3 --dry-run    # try 3 days, no upload
  python3 extractor/backfill_navhistory.py --days 730            # the real run
  python3 extractor/backfill_navhistory.py --days 730            # rerun: only missing days are fetched
  python3 extractor/backfill_navhistory.py --days 30 --refetch   # re-download to catch AMFI corrections

Needs the same .env as extract_navall.py (S3_BUCKET and AWS credentials) unless --dry-run.
Days that fail are listed in backfill_failed.txt; rerunning the same command fetches them again.
"""
import argparse
import hashlib
import os
import sys
import time
from datetime import date, timedelta

try:
    from dotenv import load_dotenv

    load_dotenv()
except ImportError:  # .env support is optional
    pass

HISTORY_URL = os.getenv("AMFI_HISTORY_URL", "https://portal.amfiindia.com/DownloadNAVHistoryReport_Po.aspx")
PREFIX = "raw/navhistory"
EXPECTED_HEADER_START = "Scheme Code;NAV Name;Plan;Option;"
DATE_FORMAT = "%d-%b-%Y"  # e.g. 09-Oct-2026
USER_AGENT = "Mozilla/5.0 (amfi-nav-pipeline; learning project)"
FAILED_LOG = "backfill_failed.txt"
ONE_DAY = timedelta(days=1)


class DayError(Exception):
    pass


def amfi_date(d: date) -> str:
    return d.strftime(DATE_FORMAT)


def fetch(d: date) -> bytes:
    import requests

    resp = requests.get(
        HISTORY_URL, params={"frmdt": amfi_date(d)}, timeout=60, headers={"User-Agent": USER_AGENT}
    )
    resp.raise_for_status()
    return resp.content


def inspect(raw: bytes, d: date):
    """Return (data_row_count, notes). Raise DayError if this is not a usable file."""
    if b"<html" in raw[:4096].lower():
        raise DayError("got an HTML page instead of data")
    lines = raw.decode("utf-8", errors="replace").splitlines()
    if not lines:
        raise DayError("empty response")
    header = lines[0].lstrip("﻿")
    if not header.startswith("Scheme Code;"):
        raise DayError(f"unexpected first line: {header[:100]!r}")

    notes = []
    if not header.startswith(EXPECTED_HEADER_START):
        notes.append(f"different header layout: {header[:100]}")
    rows, other_dates = 0, set()
    for line in lines[1:]:
        parts = line.split(";")
        if len(parts) > 1 and parts[0].strip().isdigit():
            rows += 1
            if parts[-1].strip() != amfi_date(d):
                other_dates.add(parts[-1].strip())
    if other_dates:
        notes.append(f"rows dated other than requested: {sorted(other_dates)[:3]}")
    return rows, notes


class Store:
    """The S3 side. Uses ListBucket for existence checks, which the extractor user already has."""

    def __init__(self, bucket: str):
        import boto3

        self.s3 = boto3.client("s3")
        self.bucket = bucket

    def _any(self, prefix: str) -> bool:
        resp = self.s3.list_objects_v2(Bucket=self.bucket, Prefix=prefix, MaxKeys=1)
        return resp.get("KeyCount", 0) > 0

    def has_day(self, d: date) -> bool:
        return self._any(f"{PREFIX}/{d:%Y/%m/%d}/")

    def exists(self, key: str) -> bool:
        return self._any(key)

    def put(self, key: str, raw: bytes, digest: str, d: date) -> None:
        self.s3.put_object(
            Bucket=self.bucket,
            Key=key,
            Body=raw,
            ContentType="text/plain",
            Metadata={"sha256": digest, "nav-date": d.isoformat(), "source": "amfi-nav-history"},
        )


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--days", type=int, default=730, help="how many days back from --end (default 730)")
    ap.add_argument("--end", help="last date to fetch, YYYY-MM-DD (default: yesterday)")
    ap.add_argument("--refetch", action="store_true", help="download days already in S3 (catches corrections)")
    ap.add_argument("--dry-run", action="store_true", help="download and check only; no upload")
    ap.add_argument("--sleep", type=float, default=1.0, help="seconds to pause between requests")
    args = ap.parse_args()

    end = date.fromisoformat(args.end) if args.end else date.today() - ONE_DAY
    start = end - timedelta(days=args.days - 1)

    store = None
    if not args.dry_run:
        bucket = os.getenv("S3_BUCKET")
        if not bucket:
            print("S3_BUCKET is not set (use .env or an environment variable)", file=sys.stderr)
            return 2
        store = Store(bucket)

    print(f"Backfilling {start} to {end} ({args.days} days){' [DRY RUN]' if args.dry_run else ''}")
    counts = {"uploaded": 0, "unchanged": 0, "already_had_day": 0, "no_data": 0}
    failed = []

    d = start
    try:
        while d <= end:
            if store and not args.refetch and store.has_day(d):
                counts["already_had_day"] += 1
                d += ONE_DAY
                continue
            try:
                raw = fetch(d)
                rows, notes = inspect(raw, d)
                for note in notes:
                    print(f"{d}: NOTE {note}")
                if rows == 0:
                    counts["no_data"] += 1
                    print(f"{d}: no data rows (holiday?), nothing saved")
                else:
                    digest = hashlib.sha256(raw).hexdigest()
                    key = f"{PREFIX}/{d:%Y/%m/%d}/navhistory_{d.isoformat()}_{digest[:8]}.txt"
                    if store is None:
                        print(f"{d}: {rows} rows, would upload {key}")
                    elif store.exists(key):
                        counts["unchanged"] += 1
                        print(f"{d}: unchanged, skipped")
                    else:
                        store.put(key, raw, digest, d)
                        counts["uploaded"] += 1
                        print(f"{d}: {rows} rows, uploaded {key}")
            except Exception as err:  # noqa: BLE001 - one bad day must not stop the run
                failed.append((d, str(err)))
                print(f"{d}: FAILED {err}", file=sys.stderr)
            time.sleep(args.sleep)
            d += ONE_DAY
    finally:
        with open(FAILED_LOG, "w") as fh:
            for day, err in failed:
                fh.write(f"{day}\t{err}\n")
        print("Summary: " + ", ".join(f"{k}={v}" for k, v in counts.items()) + f", failed={len(failed)}")
        if failed:
            print(f"Failed days listed in {FAILED_LOG}. Rerun the same command to retry them.")

    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
