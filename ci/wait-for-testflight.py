"""Waits until App Store Connect has finished processing this build (BUILD_NUMBER), so the
release (and the app's update banner) only appears once TestFlight can install it."""
import json, os, sys, time, urllib.parse, urllib.request

import jwt

KEY = open(os.environ["KEY_PATH"]).read()


def get(path, **query):
    token = jwt.encode(
        {"iss": os.environ["ASC_ISSUER_ID"], "exp": int(time.time()) + 600, "aud": "appstoreconnect-v1"},
        KEY, algorithm="ES256", headers={"kid": os.environ["ASC_KEY_ID"]})
    url = "https://api.appstoreconnect.apple.com" + path + "?" + urllib.parse.urlencode(query)
    req = urllib.request.Request(url, headers={"Authorization": "Bearer " + token})
    return json.load(urllib.request.urlopen(req))


app = get("/v1/apps", **{"filter[bundleId]": "dev.yashanand.handy"})["data"][0]["id"]
build = os.environ["BUILD_NUMBER"]
for _ in range(240):  # up to 40 minutes
    data = get("/v1/builds", **{"filter[app]": app, "filter[version]": build})["data"]
    state = data[0]["attributes"]["processingState"] if data else "NOT_FOUND"
    print(f"build {build}: {state}", flush=True)
    if state == "VALID":
        sys.exit(0)
    if state in ("FAILED", "INVALID"):
        sys.exit(1)
    time.sleep(10)
sys.exit("timed out waiting for TestFlight")
