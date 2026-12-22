"""Check that a generated single-release appcast references the expected assets."""

import sys
import xml.etree.ElementTree as ET
from pathlib import Path
from urllib.parse import unquote, urlsplit

SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"


def main(feed_path, build, download_prefix, image_name):
    feed = Path(feed_path)
    items = ET.parse(feed).findall("./channel/item")
    if len(items) != 1 or items[0].findtext(f"{SPARKLE}version") != build:
        raise ValueError(f"Expected one update for build {build}")

    item = items[0]
    full = item.find("enclosure")
    if full is None or full.get("url") != download_prefix + image_name:
        raise ValueError(f"Expected the full update to be {image_name}")

    deltas = item.findall(f"{SPARKLE}deltas/enclosure")
    for enclosure in [full, *deltas]:
        url = enclosure.get("url", "")
        name = unquote(urlsplit(url).path.rsplit("/", 1)[-1])
        asset = feed.parent / name
        if (url != download_prefix + name or not asset.is_file()
                or enclosure.get("length") != str(asset.stat().st_size)
                or not enclosure.get(f"{SPARKLE}edSignature")):
            raise ValueError(f"Invalid update asset in appcast: {url}")

    print(f"Verified appcast for build {build} with {len(deltas)} delta update(s).")


if __name__ == "__main__":
    try:
        main(*sys.argv[1:])
    except (ET.ParseError, OSError, ValueError) as error:
        sys.exit(f"error: {error}")
