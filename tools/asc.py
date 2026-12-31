"""Asks App Store Connect whether everything is ready for an upload: registers the app's identifier if it is not there yet
and checks that the app record exists. Uses only python and openssl. Prints no keys, names or addresses.
Environment: APPLE_TEAM_ID, ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_P8 (text of the .p8), KEY_FILE (where to write the key).
Arguments: the bundle identifier, and "register" to stop after the identifier or "testers" to let the
owner of the account test every build (internal group, needs no review by Apple)."""
import base64, json, os, re, subprocess, sys, time, urllib.error, urllib.parse, urllib.request

API = "https://api.appstoreconnect.apple.com/v1/"
b64 = lambda b: base64.urlsafe_b64encode(b).rstrip(b"=")


def secret(name):
    return re.sub(r"\s", "", os.environ.get(name, ""))


def look():
    """Is every secret of the right kind? Says which one looks wrong and what lies there instead, never the value."""
    def kind(v):
        if "PRIVATEKEY" in v: return "the text of a .p8 file"
        if re.fullmatch(r"[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}", v): return "an Issuer ID"
        if re.fullmatch(r"[A-Z0-9]{10}", v): return "a Key ID or a Team ID"
        return "something else (%d characters)" % len(v) if v else "nothing"
    need = {"APPLE_TEAM_ID": "a Key ID or a Team ID", "ASC_KEY_ID": "a Key ID or a Team ID",
            "ASC_ISSUER_ID": "an Issuer ID", "ASC_KEY_P8": "the text of a .p8 file"}
    bad = [(n, kind(secret(n))) for n, k in need.items() if kind(secret(n)) != k]
    for n, k in bad:
        print("::error::%s holds %s" % (n, k))
    if bad:
        sys.exit(2)
    if secret("APPLE_TEAM_ID") == secret("ASC_KEY_ID"):
        sys.exit("::error::APPLE_TEAM_ID and ASC_KEY_ID hold the same value")
    # A phone may lose the line breaks of the file: they are put back.
    body = re.search(r"-----BEGINPRIVATEKEY-----(.+?)-----ENDPRIVATEKEY-----", secret("ASC_KEY_P8"))
    if not body:
        sys.exit("::error::ASC_KEY_P8 is not whole: the BEGIN or END line is missing")
    with open(os.open(os.environ["KEY_FILE"], os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
        f.write("-----BEGIN PRIVATE KEY-----\n" + "\n".join(re.findall(".{1,64}", body[1])) + "\n-----END PRIVATE KEY-----\n")


def accepted(t):
    req = urllib.request.Request(API + "bundleIds?limit=1", None, {"Authorization": "Bearer " + t})
    try:
        urllib.request.urlopen(req, timeout=60).close()
        return True
    except urllib.error.HTTPError as e:
        return e.code != 401


def token(kid=None):
    now = int(time.time())
    head = {"alg": "ES256", "kid": kid or secret("ASC_KEY_ID"), "typ": "JWT"}
    body = {"iss": secret("ASC_ISSUER_ID"), "iat": now - 30, "exp": now + 600, "aud": "appstoreconnect-v1"}
    text = b64(json.dumps(head).encode()) + b"." + b64(json.dumps(body).encode())
    r = subprocess.run(["openssl", "dgst", "-sha256", "-sign", os.environ["KEY_FILE"]], input=text, capture_output=True)
    if r.returncode:
        sys.exit("::error::ASC_KEY_P8 is not a valid key: a part of the .p8 text is missing")
    der, out, at = r.stdout, b"", 2  # SEQUENCE { INTEGER r, INTEGER s } -> r | s, 32 bytes each
    for _ in range(2):
        n = der[at + 1]
        out += der[at + 2:at + 2 + n].lstrip(b"\0").rjust(32, b"\0")
        at += 2 + n
    return (text + b"." + b64(out)).decode()


def call(path, data=None, method=None):
    req = urllib.request.Request(API + path, json.dumps(data).encode() if data else None, method=method, headers={"Authorization": "Bearer " + TOKEN, "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return json.load(r) if r.status != 204 else {}
    except urllib.error.HTTPError as e:
        try:
            errs = json.load(e).get("errors", [])
        except ValueError:
            errs = []
        for x in errs:
            print("::error::Apple %s %s: %s" % (e.code, x.get("code"), x.get("title")))
        if e.code == 401:
            print("::error::Apple does not accept the key: check ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_P8")
        sys.exit("::error::App Store Connect answered %s" % e.code)


if __name__ == "__main__":
    bundle = sys.argv[1]
    look()
    TOKEN = token()
    if not accepted(TOKEN):
        if accepted(token(secret("APPLE_TEAM_ID"))):
            sys.exit("::error::ASC_KEY_ID and APPLE_TEAM_ID are swapped")
        sys.exit("::error::Apple does not accept the key: ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_P8 do not belong together, or the key is not active")
    q = urllib.parse.urlencode({"filter[identifier]": bundle, "limit": 200})
    mine = [x for x in call("bundleIds?" + q)["data"] if x["attributes"]["identifier"] == bundle]
    if not mine:
        mine = [call("bundleIds", {"data": {"type": "bundleIds", "attributes": {"identifier": bundle, "name": "Nextcloud Sync", "platform": "IOS"}}})["data"]]
        print("The identifier was registered.")
    for part, name in (("share", "Share"), ("widgets", "Widgets"), ("files", "Files")):
        full = bundle + "." + part
        q = urllib.parse.urlencode({"filter[identifier]": full, "limit": 200})
        if not [x for x in call("bundleIds?" + q)["data"] if x["attributes"]["identifier"] == full]:
            call("bundleIds", {"data": {"type": "bundleIds", "attributes": {"identifier": full, "name": "Nextcloud Sync " + name, "platform": "IOS"}}})
            print("Registered: " + part)
    seed = mine[0]["attributes"].get("seedId")
    if seed and seed != secret("APPLE_TEAM_ID"):
        sys.exit("::error::APPLE_TEAM_ID is not the team of this key")
    print("The four secrets are right, the identifier is registered.")
    if sys.argv[2:] == ["register"]:
        for x in sorted(call("bundleIds?limit=200")["data"], key=lambda x: x["attributes"]["identifier"]):
            if "nextcloudsync" in x["attributes"]["identifier"]:
                on = [c["attributes"]["capabilityType"] for c in call("bundleIds/%s/bundleIdCapabilities" % x["id"])["data"]]
                print("%s: App Groups %s" % (x["attributes"]["identifier"], "on" if "APP_GROUPS" in on else "off"))
        # What Apple would really allow: a profile lists the groups that were chosen, the checkbox does not.
        # A profile made for this look is removed at once.
        certs = [c for c in call("certificates?limit=200")["data"] if "DISTRIBUTION" in c["attributes"]["certificateType"]]
        print("Distribution certificates: %s" % sorted(c["attributes"]["certificateType"] for c in certs))
        for x in call("bundleIds?limit=200")["data"] if certs else []:
            name = x["attributes"]["identifier"]
            if name not in (bundle, bundle + ".files"):
                continue
            made = call("profiles", {"data": {"type": "profiles", "attributes": {"name": "look " + name, "profileType": "IOS_APP_STORE"},
                "relationships": {"bundleId": {"data": {"type": "bundleIds", "id": x["id"]}},
                                  "certificates": {"data": [{"type": "certificates", "id": certs[0]["id"]}]}}}})["data"]
            text = base64.b64decode(made["attributes"].get("profileContent") or "")
            call("profiles/" + made["id"], method="DELETE")
            print("%s may use the groups: %s" % (name, sorted({g.decode() for g in re.findall(rb"<string>(group\.[^<]*)</string>", text)})))
        # The first identifier of this app, before it was renamed.
        q = urllib.parse.urlencode({"filter[identifier]": "app.tuchka.ios"})
        for old in [x for x in call("bundleIds?" + q)["data"] if x["attributes"]["identifier"] == "app.tuchka.ios"]:
            if call("apps?" + urllib.parse.urlencode({"filter[bundleId]": "app.tuchka.ios"}))["data"]:
                print("The old identifier has an app record, it stays.")
            else:
                call("bundleIds/" + old["id"], method="DELETE")
                print("The old identifier was removed.")
        sys.exit(0)
    q = urllib.parse.urlencode({"filter[bundleId]": bundle})
    apps = [x for x in call("apps?" + q)["data"] if x["attributes"]["bundleId"] == bundle]
    if not apps:
        sys.exit("::error::There is no app record yet: App Store Connect > Apps > + > New App, bundle ID " + bundle)
    print("App Store Connect is ready.")
    app = apps[0]["id"]
    if sys.argv[2:] == ["testers"]:
        groups = [g for g in call("apps/%s/betaGroups?limit=50" % app)["data"] if g["attributes"].get("isInternalGroup")]
        if not groups:
            groups = [call("betaGroups", {"data": {"type": "betaGroups",
                "attributes": {"name": "Nextcloud Sync", "isInternalGroup": True, "hasAccessToAllBuilds": True},
                "relationships": {"app": {"data": {"type": "apps", "id": app}}}}})["data"]]
            print("The internal group was made.")
        group = groups[0]["id"]
        print("Every build goes to the group by itself: %s" % groups[0]["attributes"].get("hasAccessToAllBuilds"))
        if call("betaGroups/%s/betaTesters?limit=5" % group)["data"]:
            print("The group has testers already.")
        else:
            owner = [u["attributes"] for u in call("users?limit=200")["data"] if "ACCOUNT_HOLDER" in u["attributes"].get("roles", [])]
            if not owner:
                sys.exit("::error::The owner of the account was not found")
            call("betaTesters", {"data": {"type": "betaTesters",
                "attributes": {"email": owner[0]["username"], "firstName": owner[0].get("firstName"), "lastName": owner[0].get("lastName")},
                "relationships": {"betaGroups": {"data": [{"type": "betaGroups", "id": group}]}}}})
            print("The owner of the account is a tester now.")
        builds = call("builds?filter[app]=%s&limit=5&sort=-uploadedDate" % app)["data"]
        print("Builds at Apple: " + (", ".join("%s %s" % (b["attributes"]["version"], b["attributes"]["processingState"]) for b in builds) or "none"))
        for u in call("apps/%s/buildUploads?limit=3" % app)["data"]:
            st = u["attributes"].get("state") or {}
            print("Upload %s: %s" % (u["attributes"].get("cfBundleVersion"), st.get("state")))
            for k in ("errors", "warnings"):
                for x in st.get(k) or []:
                    print("  Apple %s: %s %s" % (k, x.get("code"), x.get("description")))
