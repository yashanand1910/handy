"""Sets up Handy on the App Store through the App Store Connect API, idempotently: the price
(free), the listing (subtitle, description, keywords, URLs, category, review notes) and its
screenshots. Run by the store workflow. Steps: listing, screenshots (default: both), status
(check the draft), review (submissions, and any subscription or in-app purchase left: Handy
is free), build:NUMBER (attach a processed build without submitting) and submit:NUMBER (send
that build to App Review, refused while any product exists)."""
import hashlib, json, os, sys, time, urllib.error, urllib.parse, urllib.request

import jwt

KEY = open(os.environ["KEY_PATH"]).read()
BUNDLE = "dev.yashanand.handy"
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


def free():
    """The app's price: free, everywhere."""
    points = get_all(f"/v1/apps/{APP}/appPricePoints", **{"filter[territory]": "USA"})
    zero = next(p for p in points if p["attributes"]["customerPrice"] in ("0", "0.0", "0.00"))
    call("POST", "/v1/appPriceSchedules", {
        "data": {"type": "appPriceSchedules", "relationships": {
            "app": {"data": ref("apps", APP)},
            "baseTerritory": {"data": ref("territories", "USA")},
            "manualPrices": {"data": [{"type": "appPrices", "id": "${price}"}]}}},
        "included": [{"type": "appPrices", "id": "${price}", "attributes": {"startDate": None},
                      "relationships": {"appPricePoint": {"data": ref("appPricePoints", zero["id"])}}}]})
    print("price: free")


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
    # Don't retire an existing image until Apple has accepted its replacement.
    for _ in range(30):
        state = call("GET", f"/v1/{kind}/{asset['id']}")["data"]["attributes"]["assetDeliveryState"]["state"]
        if state == "COMPLETE":
            return
        if state == "FAILED":
            break
        time.sleep(3)
    raise SystemExit(f"{os.path.basename(path)}: {state}")


def version(*, create_missing=True):
    """The version being prepared (1.0 until it's live)."""
    versions = get_all(f"/v1/apps/{APP}/appStoreVersions", **{"filter[platform]": "IOS"})
    editable = [v for v in versions if v["attributes"]["appStoreState"] in
                ("PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED", "METADATA_REJECTED")]
    for draft in editable:
        if draft["attributes"]["versionString"] == LISTING["version"]:
            return draft
    if not create_missing or editable:
        raise SystemExit("No editable iOS version " + LISTING["version"])
    return create("appStoreVersions", {"platform": "IOS", "versionString": LISTING["version"]}, app=ref("apps", APP))


def listing():
    free()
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
    if not detail and not ("contactEmail" in attrs and "contactPhone" in attrs):
        todo.append("App Review contact (email, phone): App Store Connect, the version page, App Review Information")
    elif detail:
        call("PATCH", f"/v1/appStoreReviewDetails/{detail['id']}", {"data": {"type": "appStoreReviewDetails", "id": detail["id"], "attributes": attrs}})
    else:
        create("appStoreReviewDetails", attrs, appStoreVersion=ref("appStoreVersions", v["id"]))
    print("listing set for version", v["attributes"]["versionString"])


def screenshots():
    """Upload the reviewed, numbered gallery in order, not raw simulator captures."""
    root = os.path.join(HERE, "..", "store", "screenshots")
    gallery = {}
    for display in ("APP_IPHONE_67", "APP_IPAD_PRO_3GEN_129"):
        folder = os.path.join(root, display)
        files = sorted(f for f in os.listdir(folder) if f.endswith((".png", ".jpg")))
        if not 1 <= len(files) <= 10 or any(not f.startswith(f"{i:02}-") for i, f in enumerate(files, 1)):
            raise SystemExit(f"Invalid screenshot sequence: {display}")
        gallery[display] = files
    v = version()
    loc = next(l for l in get_all(f"/v1/appStoreVersions/{v['id']}/appStoreVersionLocalizations")
               if l["attributes"]["locale"] == "en-US")
    sets = {s["attributes"]["screenshotDisplayType"]: s for s in get_all(f"/v1/appStoreVersionLocalizations/{loc['id']}/appScreenshotSets")}
    for display, files in gallery.items():
        s = sets.get(display) or create("appScreenshotSets", {"screenshotDisplayType": display},
                                       appStoreVersionLocalization=ref("appStoreVersionLocalizations", loc["id"]))
        path = f"/v1/appScreenshotSets/{s['id']}/appScreenshots"
        old = get_all(path)

        def retire():
            # Retire from the back so the original cover stays until the new set is ready.
            call("DELETE", f"/v1/appScreenshots/{old.pop()['id']}")

        for i, f in enumerate(files):
            if i + len(old) == 10:  # Apple's per-device capacity
                retire()
            upload("appScreenshots", os.path.join(root, display, f), appScreenshotSet=ref("appScreenshotSets", s["id"]))
        while old:
            retire()
        if [shot["attributes"]["fileName"] for shot in get_all(path)] != files:
            raise SystemExit(f"{display}: verify screenshot order in App Store Connect")
        print(f"{display}: {len(files)} screenshots")


def draft(number=None):
    """Check the draft or attach a specific build. Replace a selection only after a rejection; never submit."""
    v = version(create_missing=False)
    path = f"/v1/appStoreVersions/{v['id']}"
    build = call("GET", path + "/build").get("data")
    if number:
        if not number.isdecimal():
            raise SystemExit("Expected a numeric build number")
        rejected = v["attributes"]["appStoreState"] in ("REJECTED", "METADATA_REJECTED", "DEVELOPER_REJECTED")
        if build and build["attributes"]["version"] != number and not rejected:
            raise SystemExit("A different build is already attached. Review it in App Store Connect.")
        if not build or build["attributes"]["version"] != number:  # a rejected version takes the new build
            candidates = get_all("/v1/builds", **{"filter[app]": APP, "filter[version]": number,
                                                   "filter[preReleaseVersion.version]": LISTING["version"]})
            if len(candidates) != 1 or candidates[0]["attributes"]["processingState"] != "VALID" or candidates[0]["attributes"]["expired"]:
                raise SystemExit("Expected one processed, unexpired build for this version")
            call("PATCH", path + "/relationships/build", {"data": ref("builds", candidates[0]["id"])})
            build = call("GET", path + "/build")["data"]
            if not build or build["attributes"]["version"] != number:
                raise SystemExit("Build selection not confirmed")
    print("draft:", v["attributes"]["versionString"], v["attributes"]["appStoreState"],
          "build:", build["attributes"]["version"] if build else "none")
    for info in get_all(f"/v1/apps/{APP}/appInfos"):
        rating = info["attributes"].get("appStoreAgeRating")
        print("age rating:", rating or "not reported")
        if not rating:
            declaration = call("GET", f"/v1/appInfos/{info['id']}/ageRatingDeclaration").get("data")
            answers = declaration["attributes"] if declaration else {}
            print("age questionnaire: fields with values:", sum(v is not None for v in answers.values()))
    loc = next(l for l in get_all(path + "/appStoreVersionLocalizations") if l["attributes"]["locale"] == "en-US")
    print("listing matches:", all(loc["attributes"].get(k) == LISTING[k] for k in ("description", "keywords", "promotionalText")))
    for group in get_all(f"/v1/appStoreVersionLocalizations/{loc['id']}/appScreenshotSets"):
        images = get_all(f"/v1/appScreenshotSets/{group['id']}/appScreenshots")
        print(group["attributes"]["screenshotDisplayType"], len(images),
              [image["attributes"]["assetDeliveryState"]["state"] for image in images])


def products():
    """Handy is free: every subscription and in-app purchase the app still has, as
    (kind, id, product id, state). Should be none."""
    out = []
    for g in get_all(f"/v1/apps/{APP}/subscriptionGroups"):
        out.append(("subscriptionGroups", g["id"], g["attributes"]["referenceName"], ""))
        for s in get_all(f"/v1/subscriptionGroups/{g['id']}/subscriptions"):
            out.append(("subscriptions", s["id"], s["attributes"]["productId"], s["attributes"].get("state", "")))
    for p in get_all(f"/v1/apps/{APP}/inAppPurchasesV2"):
        out.append(("inAppPurchases", p["id"], p["attributes"]["productId"], p["attributes"].get("state", "")))
    return out


def review():
    """What's with App Review: the app's submissions, their items, and its products."""
    for r in get_all("/v1/reviewSubmissions", **{"filter[app]": APP, "filter[platform]": "IOS"}):
        items = get_all(f"/v1/reviewSubmissions/{r['id']}/items")
        print("submission", r["id"], r["attributes"]["state"], r["attributes"].get("submittedDate"),
              [(i["attributes"].get("state"), [k for k, v in i.get("relationships", {}).items() if v.get("data")]) for i in items])
    found = products()
    print("products:", found or "none")


def submit(number):
    """Submit the prepared version for App Review, only if the draft is complete."""
    if products():
        raise SystemExit("Handy is free, but the app still has subscriptions or in-app purchases: run review")
    v = version(create_missing=False)
    path = f"/v1/appStoreVersions/{v['id']}"
    build = call("GET", path + "/build").get("data")
    if not build or build["attributes"]["version"] != number:
        raise SystemExit(f"Build {number} isn't the attached build")
    loc = next(l for l in get_all(path + "/appStoreVersionLocalizations") if l["attributes"]["locale"] == "en-US")
    if any(loc["attributes"].get(k) != LISTING[k] for k in ("description", "keywords", "promotionalText")):
        raise SystemExit("The listing differs from store/listing.json: run listing first")
    sets = get_all(f"/v1/appStoreVersionLocalizations/{loc['id']}/appScreenshotSets")
    shots = [x for st in sets for x in get_all(f"/v1/appScreenshotSets/{st['id']}/appScreenshots")]
    if len(sets) < 2 or any(x["attributes"]["assetDeliveryState"]["state"] != "COMPLETE" for x in shots):
        raise SystemExit("Screenshots are missing or still processing")
    attrs = call("GET", f"/v1/apps/{APP}")["data"]["attributes"]
    if not attrs.get("contentRightsDeclaration"):
        # Handy shows the user's own sessions from their own machines
        call("PATCH", f"/v1/apps/{APP}", {"data": {"type": "apps", "id": APP, "attributes": {
            "contentRightsDeclaration": "DOES_NOT_USE_THIRD_PARTY_CONTENT"}}})
        print("content rights: does not use third-party content")
    open_ = [r for r in get_all("/v1/reviewSubmissions", **{"filter[app]": APP, "filter[platform]": "IOS"})
             if r["attributes"]["state"] in ("READY_FOR_REVIEW", "WAITING_FOR_REVIEW", "IN_REVIEW", "UNRESOLVED_ISSUES")]
    if any(r["attributes"]["state"] in ("WAITING_FOR_REVIEW", "IN_REVIEW") for r in open_):
        raise SystemExit("A submission is already with App Review")
    # a rejected submission (UNRESOLVED_ISSUES) is resubmitted, keeping its thread with App Review
    sub = open_[0] if open_ else create("reviewSubmissions", {"platform": "IOS"}, app=ref("apps", APP))
    items = get_all(f"/v1/reviewSubmissions/{sub['id']}/items")
    for i in items:
        if i["attributes"].get("state") == "REJECTED":  # the fix for a rejection
            call("PATCH", f"/v1/reviewSubmissionItems/{i['id']}", {"data": {"type": "reviewSubmissionItems",
                 "id": i["id"], "attributes": {"resolved": True}}})
    if not items:
        create("reviewSubmissionItems", {}, reviewSubmission=ref("reviewSubmissions", sub["id"]),
               appStoreVersion=ref("appStoreVersions", v["id"]))
    call("PATCH", f"/v1/reviewSubmissions/{sub['id']}", {"data": {"type": "reviewSubmissions", "id": sub["id"],
         "attributes": {"submitted": True}}})
    state = call("GET", f"/v1/reviewSubmissions/{sub['id']}")["data"]["attributes"]["state"]
    print(f"submitted {v['attributes']['versionString']} (build {number}) for review: {state}")


steps = sys.argv[1:] or ["listing", "screenshots"]
for step in steps:
    print(f"== {step}", flush=True)
    if step.startswith("build:"):
        draft(step.removeprefix("build:"))
    elif step.startswith("submit:"):
        submit(step.removeprefix("submit:"))
    else:
        {"listing": listing, "screenshots": screenshots, "status": draft, "review": review}[step]()
for t in todo:
    print("To do by hand:", t)
print("Only submit:NUMBER sends the app to App Review.")
