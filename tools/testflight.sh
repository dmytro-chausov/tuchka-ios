#!/bin/bash
# Signs the archive with Apple's cloud certificate (nothing is stored here) and sends it to TestFlight.
# The log of a public repository is public: Apple's tools write to a private file, only cleaned error lines are shown.
set -euo pipefail
umask 077
missing=""
for n in APPLE_TEAM_ID ASC_KEY_ID ASC_ISSUER_ID ASC_KEY_P8; do [ -n "${!n:-}" ] || missing="$missing $n"; done
if [ -n "$missing" ]; then echo "::error::The app was built. Secrets are missing:$missing"; exit 1; fi
team=$(printf %s "$APPLE_TEAM_ID" | tr -d '[:space:]')
kid=$(printf %s "$ASC_KEY_ID" | tr -d '[:space:]')
iss=$(printf %s "$ASC_ISSUER_ID" | tr -d '[:space:]')

work=$(mktemp -d "$RUNNER_TEMP/sign.XXXXXX")
trap 'rm -rf "$work"' EXIT
export KEY_FILE="$work/key.p8"
python3 tools/asc.py "$BUNDLE"
unset ASC_KEY_P8

# The archive has no signature. A local one tells the export which rights the app needs (without its own
# identifier TestFlight refuses it and the Keychain does not work).
archive="$RUNNER_TEMP/Tuchka.xcarchive"
app="$archive/Products/Applications/Tuchka.app"
cat > "$work/rights.plist" <<X
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>application-identifier</key><string>$team.$BUNDLE</string>
<key>com.apple.developer.team-identifier</key><string>$team</string>
<key>keychain-access-groups</key><array><string>$team.$BUNDLE</string></array>
</dict></plist>
X
for f in "$app"/Frameworks/*.framework; do if [ -e "$f" ]; then codesign -f -s - "$f" 2>/dev/null; fi; done
# The Files extension needs an App Group that the app has too.
group() { /usr/libexec/PlistBuddy -c "Add :com.apple.security.application-groups array" -c "Add :com.apple.security.application-groups:0 string group.$BUNDLE" "$1"; }
# The extensions share the Keychain group of the app: this is how they learn the sign-in.
for x in "$app"/PlugIns/*.appex; do
  id=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$x/Info.plist")
  sed "s|<string>$team.$BUNDLE</string>|<string>$team.$id</string>|" "$work/rights.plist" > "$work/x.plist"
  /usr/libexec/PlistBuddy -c "Set :keychain-access-groups:0 $team.$BUNDLE" "$work/x.plist"
  case "$x" in *TuchkaFiles.appex) group "$work/x.plist";; esac
  codesign -f -s - --entitlements "$work/x.plist" "$x" 2>/dev/null
done
group "$work/rights.plist"
codesign -f -s - --entitlements "$work/rights.plist" "$app" 2>/dev/null

run() { # destination
  cat > "$work/options.plist" <<X
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>method</key><string>app-store-connect</string>
<key>destination</key><string>$1</string>
<key>signingStyle</key><string>automatic</string>
<key>teamID</key><string>$team</string>
<key>manageAppVersionAndBuildNumber</key><false/>
<key>uploadSymbols</key><true/>
</dict></plist>
X
  if ! xcodebuild -exportArchive -archivePath "$archive" -exportOptionsPlist "$work/options.plist" -exportPath "$work/$1" \
      -allowProvisioningUpdates -authenticationKeyPath "$KEY_FILE" -authenticationKeyID "$kid" -authenticationKeyIssuerID "$iss" > "$work/log" 2>&1; then
    grep -iE "error|ITMS|invalid|agreement|denied|app group|capabilit|entitlement|not (found|allowed|permitted)" "$work/log" | sort -u | head -20 \
      | sed -E 's/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+/<email>/g; s/((Apple|iPhone|iOS|iOS App) (Distribution|Development|Developer)): [^"]*/\1: <name>/g; s/[Tt]eam "[^"]*"/team <name>/g' || true
    echo "::error::Step \"$1\" failed"
    return 1
  fi
}

run export
mkdir "$work/look"
unzip -q "$work"/export/*.ipa -d "$work/look"
codesign --verify --deep --strict "$work/look/Payload/Tuchka.app" 2>/dev/null || { echo "::error::The signature is not whole"; exit 1; }
codesign -d --entitlements - --xml "$work/look/Payload/Tuchka.app" > "$work/got.plist" 2>/dev/null
got=$(/usr/libexec/PlistBuddy -c "Print :application-identifier" "$work/got.plist" 2>/dev/null || true)
/usr/libexec/PlistBuddy -c "Print :com.apple.security.application-groups" "$work/got.plist" 2>/dev/null | grep -q "group.$BUNDLE" || { echo "::error::The signed app has no App Group"; exit 1; }
[ "$got" = "$team.$BUNDLE" ] || { echo "::error::The signed app has no identifier of its own"; exit 1; }
for x in "$work"/look/Payload/Tuchka.app/PlugIns/*.appex; do
  codesign -d --entitlements - --xml "$x" > "$work/got.plist" 2>/dev/null
  /usr/libexec/PlistBuddy -c "Print :keychain-access-groups" "$work/got.plist" 2>/dev/null | grep -q "$team.$BUNDLE\$" || { echo "::error::$(basename "$x") cannot read the sign-in"; exit 1; }
done
echo "Signed."
run upload
echo "Sent to App Store Connect. Apple processes it for some minutes, then it is in TestFlight."
