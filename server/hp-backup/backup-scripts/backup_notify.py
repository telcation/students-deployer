#!/usr/bin/env python3

import argparse
import json
import sys
import urllib.request
import urllib.error
from pathlib import Path


CONFIG = Path.home() / "backup-config/.env"


def load_config():
    config = {}

    for line in CONFIG.read_text().splitlines():
        line = line.strip()

        if not line or line.startswith("#"):
            continue

        if "=" not in line:
            continue

        key, value = line.split("=", 1)
        config[key.strip()] = value.strip().strip('"').strip("'")

    return config


def notify(subject, message):
    config = load_config()

    base_url = config["NOTIFICATION_BASE_URL"].rstrip("/")
    api_key = config["NOTIFICATION_API_KEY"]

    if not base_url.startswith("https://"):
        raise ValueError("HTTPS URL required")

    if not api_key:
        raise ValueError("API key is empty")

    payload = {
        "subject": subject,
        "message": message,
        "line": True,
        "email": False,
        "line_targets": ["group"],
    }

    request = urllib.request.Request(
        base_url + "/api/notify",
        data=json.dumps(
            payload,
            ensure_ascii=False
        ).encode("utf-8"),
        headers={
            "Content-Type": "application/json",
            "X-API-Key": api_key,
        },
        method="POST",
    )

    with urllib.request.urlopen(
        request,
        timeout=5
    ) as response:

        if response.status != 202:
            raise RuntimeError(
                f"Unexpected HTTP status: {response.status}"
            )

        print("OK: NotificationAPI accepted (HTTP 202)")


def main():
    parser = argparse.ArgumentParser()

    parser.add_argument("--subject", required=True)
    parser.add_argument("--message", required=True)
    parser.add_argument("--dry-run", action="store_true")

    args = parser.parse_args()

    if not 1 <= len(args.message) <= 5000:
        print("ERROR: Invalid message length", file=sys.stderr)
        return 1

    if len(args.subject) > 200:
        print("ERROR: Invalid subject length", file=sys.stderr)
        return 1

    try:
        if args.dry_run:
            config = load_config()

            if not config["NOTIFICATION_BASE_URL"].startswith("https://"):
                raise ValueError("Invalid URL")

            if not config["NOTIFICATION_API_KEY"]:
                raise ValueError("Empty API key")

            print("OK: Notification configuration")
            print("OK: Dry run completed")
            return 0

        notify(args.subject, args.message)
        return 0

    except urllib.error.HTTPError as error:
        print(
            f"ERROR: HTTP {error.code}",
            file=sys.stderr
        )

    except Exception as error:
        print(
            f"ERROR: {type(error).__name__}",
            file=sys.stderr
        )

    return 1


if __name__ == "__main__":
    sys.exit(main())
