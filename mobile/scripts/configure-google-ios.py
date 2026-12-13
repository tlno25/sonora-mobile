"""Optional CI-time registration of an iOS OAuth public client ID."""
import os
import pathlib
import plistlib
import re

client = os.environ.get("GOOGLE_IOS_CLIENT_ID", "").strip()
if client:
    if not re.fullmatch(r"[A-Za-z0-9-]+\.apps\.googleusercontent\.com", client):
        raise SystemExit("Invalid GOOGLE_IOS_CLIENT_ID")
    path = pathlib.Path(__file__).resolve().parents[1] / "ios/App/Info.plist"
    with path.open("rb") as source:
        data = plistlib.load(source)
    data["SonoraGoogleClientID"] = client
    data["CFBundleURLTypes"].append({
        "CFBundleURLName": "io.github.tlno25.sonora-mobile.google",
        "CFBundleURLSchemes": ["com.googleusercontent.apps." + client.removesuffix(".apps.googleusercontent.com")],
    })
    with path.open("wb") as destination:
        plistlib.dump(data, destination)
