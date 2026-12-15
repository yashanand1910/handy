"""Sets up Handy on the App Store through the App Store Connect API, idempotently: the
subscription ($3.99 a month in the US, Apple's equalized prices elsewhere, a free week),
the listing (name, subtitle, description, keywords, URLs, category) and its screenshots.
Run by the store workflow; steps: subscription, listing, screenshots (default: all).
Things the API can't do (App Privacy, the Paid Apps Agreement) are printed at the end."""
import hashlib, json, os, sys, time, urllib.error, urllib.parse, urllib.request

import jwt

KEY = open(os.environ["KEY_PATH"]).read()
BUNDLE = "dev.yashanand.handy"
PRODUCT = "dev.yashanand.handy.monthly"
HERE = os.path.dirname(os.path.abspath(__file__))
LISTING = json.load(open(os.path.join(HERE, "..", "store", "listing.json")))
todo = []


def call(method, path, body=None, **query):
    token = jwt.encode(
        {"iss": os.environ["ASC_ISSUER_ID"], "exp": int(time.time()) + 600, "aud": "appstoreconnect-v1"},
        KEY, algorithm="ES256", headers={"kid": os.environ["ASC_KEY_ID"]})
    url = "https://api.appstoreconnect.apple.com" + path + ("?" + urllib.parse.urlencode(query) if query else "")
    req = urllib.request.Request(url, method=method, data=json.dumps(body).encode() if body else None,
                                 headers={"Authorization": "Bearer " + token, "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req) as r:
            raw = r.read()
            return json.loads(raw) if raw else {}
    except urllib.error.HTTPError as e:
        detail = e.read().decode()
        raise SystemExit(f"{method} {path}: {e.code} {detail}")


def get_all(path, **query):
    out, query = [], {"limit": 200, **query}
    while path:
        page = call("GET", path, **query)
        out += page["data"]
        nxt = page.get("links", {}).get("next")
        if not nxt:
            break
        u = urllib.parse.urlparse(nxt)
        path, query = u.path, dict(urllib.parse.parse_qsl(u.query))
    return out


def create(kind, attributes, **rels):
    data = {"type": kind, "attributes": attributes,
            "relationships": {k: {"data": v} for k, v in rels.items()}}
    return call("POST", f"/v1/{kind}", {"data": data})["data"]


def ref(kind, id):
    return {"type": kind, "id": id}


app = call("GET", "/v1/apps", **{"filter[bundleId]": BUNDLE})["data"][0]
APP = app["id"]
print("app", APP, app["attributes"]["name"])


def subscription():
    groups = get_all(f"/v1/apps/{APP}/subscriptionGroups")
    group = next((g for g in groups if g["attributes"]["referenceName"] == "Handy"), None)
    if not group:
        group = create("subscriptionGroups", {"referenceName": "Handy"}, app=ref("apps", APP))
        create("subscriptionGroupLocalizations", {"name": "Handy", "locale": "en-US"},
               subscriptionGroup=ref("subscriptionGroups", group["id"]))
        print("created group")
    subs = get_all(f"/v1/subscriptionGroups/{group['id']}/subscriptions")
    sub = next((s for s in subs if s["attributes"]["productId"] == PRODUCT), None)
    if not sub:
        sub = create("subscriptions", {"name": "Handy monthly", "productId": PRODUCT, "subscriptionPeriod": "ONE_MONTH",
                                       "familySharable": False, "groupLevel": 1,
                                       "reviewNote": LISTING["subscription"]["reviewNote"]},
                     group=ref("subscriptionGroups", group["id"]))
        create("subscriptionLocalizations", {"name": "Handy", "locale": "en-US",
                                             "description": LISTING["subscription"]["description"]},
               subscription=ref("subscriptions", sub["id"]))
        print("created subscription", sub["id"])
    SUB = sub["id"]

    # Price: $3.99 in the US, and Apple's equalized price in every other territory
    if not get_all(f"/v1/subscriptions/{SUB}/prices"):
        points = get_all(f"/v1/subscriptions/{SUB}/pricePoints", **{"filter[territory]": "USA"})
        us = next(p for p in points if p["attributes"]["customerPrice"] == "3.99")
        eq = get_all(f"/v1/subscriptionPricePoints/{us['id']}/equalizations")
        for p in [us] + eq:
            create("subscriptionPrices", {"preserveCurrentPrice": False},
                   subscription=ref("subscriptions", SUB), subscriptionPricePoint=ref("subscriptionPricePoints", p["id"]))
        print(f"prices set in {1 + len(eq)} territories")

    territories = [t["id"] for t in get_all("/v1/territories")]
    if not call("GET", f"/v1/subscriptions/{SUB}/subscriptionAvailability").get("data"):
        create("subscriptionAvailabilities", {"availableInNewTerritories": True},
               subscription=ref("subscriptions", SUB), availableTerritories=[ref("territories", t) for t in territories])
        print("available everywhere")

    # The first week free, in every territory
    have = {o["relationships"]["territory"]["data"]["id"] for o in
            get_all(f"/v1/subscriptions/{SUB}/introductoryOffers", include="territory")
            if o.get("relationships", {}).get("territory", {}).get("data")}
    for t in territories:
        if t not in have:
            create("subscriptionIntroductoryOffers", {"duration": "ONE_WEEK", "offerMode": "FREE_TRIAL", "numberOfPeriods": 1},
                   subscription=ref("subscriptions", SUB), territory=ref("territories", t))
    print("free week offered")

    shot = os.path.join(HERE, "..", "store", "review-paywall.png")
    if os.path.exists(shot) and not call("GET", f"/v1/subscriptions/{SUB}/appStoreReviewScreenshot").get("data"):
        upload("subscriptionAppStoreReviewScreenshots", shot, subscription=ref("subscriptions", SUB))
        print("review screenshot uploaded")


def upload(kind, path, **rels):
    """Apple's upload: reserve, PUT the parts, commit with the checksum."""
    data = open(path, "rb").read()
    asset = create(kind, {"fileName": os.path.basename(path), "fileSize": len(data)}, **rels)
    for op in asset["attributes"]["uploadOperations"]:
        part = data[op["offset"]:op["offset"] + op["length"]]
        req = urllib.request.Request(op["url"], method=op["method"], data=part,
                                     headers={h["name"]: h["value"] for h in op["requestHeaders"]})
        urllib.request.urlopen(req).read()
    call("PATCH", f"/v1/{kind}/{asset['id']}", {"data": {"type": kind, "id": asset["id"], "attributes": {
        "uploaded": True, "sourceFileChecksum": hashlib.md5(data).hexdigest()}}})


def version():
    """The version being prepared (1.0 until it's live)."""
    versions = get_all(f"/v1/apps/{APP}/appStoreVersions", **{"filter[platform]": "IOS"})
    editable = [v for v in versions if v["attributes"]["appStoreState"] in
                ("PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED", "METADATA_REJECTED")]
    if editable:
        return editable[0]
    return create("appStoreVersions", {"platform": "IOS", "versionString": LISTING["version"]}, app=ref("apps", APP))


def listing():
    info = get_all(f"/v1/apps/{APP}/appInfos")[0]
    call("PATCH", f"/v1/appInfos/{info['id']}", {"data": {"type": "appInfos", "id": info["id"], "relationships": {
        "primaryCategory": {"data": ref("appCategories", "DEVELOPER_TOOLS")},
        "secondaryCategory": {"data": ref("appCategories", "PRODUCTIVITY")}}}})
    for loc in get_all(f"/v1/appInfos/{info['id']}/appInfoLocalizations"):
        if loc["attributes"]["locale"] == "en-US":
            call("PATCH", f"/v1/appInfoLocalizations/{loc['id']}", {"data": {"type": "appInfoLocalizations", "id": loc["id"],
                 "attributes": {"subtitle": LISTING["subtitle"],
                                "privacyPolicyUrl": "https://handy.yashanand.dev/privacy"}}})
    v = version()
    for loc in get_all(f"/v1/appStoreVersions/{v['id']}/appStoreVersionLocalizations"):
        if loc["attributes"]["locale"] == "en-US":
            call("PATCH", f"/v1/appStoreVersionLocalizations/{loc['id']}", {"data": {
                "type": "appStoreVersionLocalizations", "id": loc["id"], "attributes": {
                    "description": LISTING["description"], "keywords": LISTING["keywords"],
                    "promotionalText": LISTING["promotionalText"],
                    "marketingUrl": "https://handy.yashanand.dev", "supportUrl": "https://handy.yashanand.dev/support"}}})
    call("PATCH", f"/v1/appStoreVersions/{v['id']}", {"data": {"type": "appStoreVersions", "id": v["id"],
         "attributes": {"copyright": LISTING["copyright"]}}})
    # App Review: no account needed, the demo shows every screen
    detail = call("GET", f"/v1/appStoreVersions/{v['id']}/appStoreReviewDetail").get("data")
    attrs = {"demoAccountRequired": False, "notes": LISTING["reviewNotes"], "contactFirstName": "Yash",
             "contactLastName": "Anand", "contactEmail": os.environ.get("REVIEW_EMAIL", ""),
             "contactPhone": os.environ.get("REVIEW_PHONE", "")}
    attrs = {k: v2 for k, v2 in attrs.items() if v2 != ""}
    if detail:
        call("PATCH", f"/v1/appStoreReviewDetails/{detail['id']}", {"data": {"type": "appStoreReviewDetails", "id": detail["id"], "attributes": attrs}})
    else:
        create("appStoreReviewDetails", attrs, appStoreVersion=ref("appStoreVersions", v["id"]))
    print("listing set for version", v["attributes"]["versionString"])


def screenshots():
    """store/screenshots/<display type>/NN-*.png, replacing what's there."""
    root = os.path.join(HERE, "..", "store", "screenshots")
    v = version()
    loc = next(l for l in get_all(f"/v1/appStoreVersions/{v['id']}/appStoreVersionLocalizations")
               if l["attributes"]["locale"] == "en-US")
    sets = {s["attributes"]["screenshotDisplayType"]: s for s in get_all(f"/v1/appStoreVersionLocalizations/{loc['id']}/appScreenshotSets")}
    for display in sorted(os.listdir(root)):
        files = sorted(f for f in os.listdir(os.path.join(root, display)) if f.endswith(".png"))
        s = sets.get(display) or create("appScreenshotSets", {"screenshotDisplayType": display},
                                       appStoreVersionLocalization=ref("appStoreVersionLocalizations", loc["id"]))
        for old in get_all(f"/v1/appScreenshotSets/{s['id']}/appScreenshots"):
            call("DELETE", f"/v1/appScreenshots/{old['id']}")
        for f in files:
            upload("appScreenshots", os.path.join(root, display, f), appScreenshotSet=ref("appScreenshotSets", s["id"]))
        print(f"{display}: {len(files)} screenshots")


steps = sys.argv[1:] or ["subscription", "listing", "screenshots"]
for step in steps:
    print(f"== {step}", flush=True)
    {"subscription": subscription, "listing": listing, "screenshots": screenshots}[step]()
print("\nStill by hand in App Store Connect: the Paid Apps Agreement (Business), App Privacy "
      "(Data Not Collected), the age rating questionnaire, then Add for Review.")
