#!/usr/bin/env python3
"""Adds a content hash to every assets/ link in index.html: assets/site.css?v=1a2b3c4d.

The web server caches assets for a year as immutable, so a changed file is only
fetched again when its URL changes. Run this after changing anything in assets/
and before deploying. Running it again without changes leaves index.html as is.

    python3 tools/stamp-assets.py          update index.html
    python3 tools/stamp-assets.py --check  exit 1 if a stamp is missing or stale
"""
import hashlib
import pathlib
import re
import sys

SITE = pathlib.Path(__file__).resolve().parent.parent
INDEX = SITE / "index.html"
# Relative links (assets/...) and absolute ones for this page (og:image).
LINK = re.compile(r'((?:https://ayushsoftware\.com/second-screen/)?)(assets/[^"?#\s]+)(\?v=[0-9a-f]*)?(?=")')


def stamp(match: re.Match) -> str:
    prefix, path, _ = match.groups()
    file = SITE / path
    if not file.is_file():
        sys.exit(f"index.html links to {path}, which does not exist")
    digest = hashlib.sha256(file.read_bytes()).hexdigest()[:8]
    return f"{prefix}{path}?v={digest}"


def main() -> None:
    html = INDEX.read_text(encoding="utf-8")
    stamped = LINK.sub(stamp, html)
    if "--check" in sys.argv:
        if stamped != html:
            sys.exit("Asset stamps are stale: run python3 tools/stamp-assets.py")
        print("Asset stamps are up to date")
        return
    if stamped != html:
        INDEX.write_text(stamped, encoding="utf-8")
    print(f"Stamped {len(LINK.findall(stamped))} asset links")


if __name__ == "__main__":
    main()
