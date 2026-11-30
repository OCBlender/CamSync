#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'EOF'
Usage: scripts/release_appcast.sh \
  --version <semver> \
  --zip <path/to/CamSync-x.y.z.zip> \
  --download-url <https://.../CamSync-x.y.z.zip> \
  --output <path/to/appcast.xml> \
  [--signature <sparkle-eddsa-signature>] \
  [--build <build-number>] \
  [--min-os <14.0>] \
  [--notes-url <https://.../releases/tag/vx.y.z>]
EOF
}

VERSION=""
BUILD=""
ZIP_PATH=""
DOWNLOAD_URL=""
OUTPUT=""
SIGNATURE=""
MIN_OS="14.0"
NOTES_URL=""

while [ $# -gt 0 ]; do
    case "$1" in
        --version) VERSION="$2"; shift 2 ;;
        --build) BUILD="$2"; shift 2 ;;
        --zip) ZIP_PATH="$2"; shift 2 ;;
        --download-url) DOWNLOAD_URL="$2"; shift 2 ;;
        --output) OUTPUT="$2"; shift 2 ;;
        --signature) SIGNATURE="$2"; shift 2 ;;
        --min-os) MIN_OS="$2"; shift 2 ;;
        --notes-url) NOTES_URL="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
    esac
done

if [ -z "$VERSION" ] || [ -z "$ZIP_PATH" ] || [ -z "$DOWNLOAD_URL" ] || [ -z "$OUTPUT" ]; then
    echo "Error: --version, --zip, --download-url, and --output are required." >&2
    usage
    exit 1
fi

if [ ! -f "$ZIP_PATH" ]; then
    echo "Error: zip file not found: $ZIP_PATH" >&2
    exit 1
fi

BUILD="${BUILD:-$VERSION}"

python3 - "$VERSION" "$BUILD" "$ZIP_PATH" "$DOWNLOAD_URL" "$OUTPUT" "$SIGNATURE" "$MIN_OS" "$NOTES_URL" <<'PY'
import email.utils
import os
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

version, build, zip_path, download_url, output_path, signature, min_os, notes_url = sys.argv[1:]
length = str(os.path.getsize(zip_path))
pub_date = email.utils.formatdate(usegmt=True)

SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
DC_NS = "http://purl.org/dc/elements/1.1/"
ET.register_namespace("sparkle", SPARKLE_NS)
ET.register_namespace("dc", DC_NS)

out = Path(output_path)
existing_items = []
if out.exists():
    try:
        old_root = ET.parse(out).getroot()
        ch = old_root.find("channel")
        if ch is not None:
            for item in ch.findall("item"):
                sv = item.find(f"{{{SPARKLE_NS}}}shortVersionString")
                if sv is not None and sv.text == version:
                    continue
                existing_items.append(item)
    except ET.ParseError:
        pass

rss = ET.Element("rss", {"version": "2.0"})
channel = ET.SubElement(rss, "channel")
ET.SubElement(channel, "title").text = "CamSync Updates"
ET.SubElement(channel, "link").text = "https://github.com/OCBlender/CamSync"
ET.SubElement(channel, "description").text = "CamSync macOS release feed"
ET.SubElement(channel, "language").text = "en"

item = ET.SubElement(channel, "item")
ET.SubElement(item, "title").text = f"Version {version}"
ET.SubElement(item, "pubDate").text = pub_date
ET.SubElement(item, f"{{{SPARKLE_NS}}}version").text = build
ET.SubElement(item, f"{{{SPARKLE_NS}}}shortVersionString").text = version
ET.SubElement(item, f"{{{SPARKLE_NS}}}minimumSystemVersion").text = min_os
if notes_url:
    ET.SubElement(item, f"{{{SPARKLE_NS}}}releaseNotesLink").text = notes_url

enc_attrib = {
    "url": download_url,
    "length": length,
    "type": "application/octet-stream",
}
if signature:
    enc_attrib[f"{{{SPARKLE_NS}}}edSignature"] = signature
ET.SubElement(item, "enclosure", enc_attrib)

for old_item in existing_items[:19]:
    channel.append(old_item)

ET.indent(rss, space="  ")
out.parent.mkdir(parents=True, exist_ok=True)
ET.ElementTree(rss).write(out, encoding="utf-8", xml_declaration=True)
print(f"Wrote Sparkle appcast to {out} (version={version}, bytes={length}, signed={bool(signature)})")
PY
