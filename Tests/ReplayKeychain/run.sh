#!/bin/zsh
# Local macOS Keychain verification and signing-feasibility harness for ReplayVault.
#
# Usage:
#   Tests/ReplayKeychain/run.sh
#       Runs the default local signing matrix (ad-hoc, no credentials/provisioning)
#       and verifies ReplayVault fails closed without a profile-backed entitlement.
#
#   Tests/ReplayKeychain/run.sh --diagnose-local
#       Also tests any locally installed Apple Development / Developer ID Application
#       certificates (without provisioning profiles) to diagnose macOS signing feasibility.
#
#   Tests/ReplayKeychain/run.sh --list-profiles
#       Read-only scan of locally installed signing identities and macOS provisioning
#       profiles for this Mac (checks Prism, dev.lospi.Prism, wildcards, and usability).
#
#   Tests/ReplayKeychain/run.sh --auto-profile [--bundle-id <id>] [--identity <SHA1|name>]
#       Defaults to dev.lospi.Prism. Pass --bundle-id for another explicit target.
#       Auto-discovers the best locally installed usable macOS provisioning profile for
#       this Mac (matching a local signing certificate, device UDID, expiration, and
#       keychain-access-groups) and runs the full isolated device-only Keychain suite.
#
#   Tests/ReplayKeychain/run.sh --profile /path/to/App.provisionprofile [--bundle-id <id>] [--identity <SHA1|name>]
#       Verifies the supplied provisioning profile and matching local signing identity,
#       builds a temporary macOS .app bundle embedding the profile and entitlements
#       derived from Prism/Resources/PrismReplay.entitlements, then runs the full
#       device-only Data Protection Keychain verification suite.
#
# Safety invariants:
#   - Never edits Prism/Sources/Replay/ReplayVault.swift or production signing/entitlements.
#   - Never reads, writes, or deletes the user's production ReplayVault Keychain item.
#   - Compiles a temporary isolated copy of ReplayVault.swift with a unique per-run UUID
#     service and account, verified before compilation to exclude production identifiers.
#   - Cleans up temporary bundles, vaults, and ephemeral Keychain items on exit.

set -euo pipefail

here=${0:A:h}
repo=${here:h:h}
vault_src="$repo/Prism/Sources/Replay/ReplayVault.swift"
prod_entitlements="$repo/Prism/Resources/Prism.entitlements"
replay_entitlements="$repo/Prism/Resources/PrismReplay.entitlements"

diagnose_local=0
list_profiles=0
auto_profile=0
profile_path=""
explicit_identity=""
requested_bundle_id=""

while (( $# > 0 )); do
  case "$1" in
    --diagnose-local)
      diagnose_local=1
      shift
      ;;
    --list-profiles|--check-profiles)
      list_profiles=1
      shift
      ;;
    --auto-profile)
      auto_profile=1
      shift
      ;;
    --profile)
      shift
      [[ $# -gt 0 ]] || { echo "Missing path after --profile" >&2; exit 2; }
      profile_path="$1"
      shift
      ;;
    --bundle-id)
      shift
      [[ $# -gt 0 ]] || { echo "Missing bundle identifier after --bundle-id" >&2; exit 2; }
      requested_bundle_id="$1"
      shift
      ;;
    --identity)
      shift
      [[ $# -gt 0 ]] || { echo "Missing identity after --identity" >&2; exit 2; }
      explicit_identity="$1"
      shift
      ;;
    -h|--help)
      sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

if (( auto_profile == 1 )) && [[ -n "$profile_path" ]]; then
  echo "Cannot combine --auto-profile with --profile" >&2
  exit 2
fi

inspect_or_resolve_profiles() {
  local mode="$1"
  local explicit_profile="$2"
  local req_bundle="$3"
  local req_identity="$4"
  python3 - "$mode" "$explicit_profile" "$req_bundle" "$req_identity" <<'PY'
import datetime
import hashlib
import json
import pathlib
import plistlib
import re
import subprocess
import sys

mode, explicit_profile, req_bundle, req_identity = sys.argv[1:5]

PROFILE_DIRS = [
    pathlib.Path.home() / "Library/Developer/Xcode/UserData/Provisioning Profiles",
    pathlib.Path.home() / "Library/MobileDevice/Provisioning Profiles",
    pathlib.Path("/Library/MobileDevice/Provisioning Profiles"),
]


def get_valid_identities():
    try:
        out = subprocess.check_output(
            ["security", "find-identity", "-v", "-p", "codesigning"],
            text=True,
            stderr=subprocess.DEVNULL,
        )
    except Exception:
        return []
    identities = []
    seen = set()
    for line in out.splitlines():
        m = re.match(r'\s*\d+\)\s+([0-9A-Fa-f]{40})\s+"(.+)"', line)
        if m:
            sha1 = m.group(1).upper()
            name = m.group(2)
            if sha1 not in seen:
                seen.add(sha1)
                identities.append({"sha1": sha1, "name": name})
    return identities


def get_cert_team_ids(target_sha1s):
    if not target_sha1s:
        return {}
    try:
        out = subprocess.check_output(
            ["security", "find-certificate", "-a", "-Z", "-p"],
            text=True,
            stderr=subprocess.DEVNULL,
        )
    except Exception:
        return {}
    teams = {}
    current_sha1 = None
    in_pem = False
    pem_lines = []
    for line in out.splitlines():
        if line.startswith("SHA-1 hash:"):
            current_sha1 = line.split(":", 1)[1].strip().upper()
        elif line == "-----BEGIN CERTIFICATE-----":
            in_pem = True
            pem_lines = [line]
        elif in_pem:
            pem_lines.append(line)
            if line == "-----END CERTIFICATE-----":
                in_pem = False
                if current_sha1 in target_sha1s and current_sha1 not in teams:
                    pem = "\n".join(pem_lines) + "\n"
                    try:
                        subj = subprocess.check_output(
                            ["openssl", "x509", "-noout", "-subject"],
                            input=pem,
                            text=True,
                            stderr=subprocess.DEVNULL,
                        )
                        m = re.search(r"OU=([^,/\n]+)", subj)
                        if m:
                            teams[current_sha1] = m.group(1).strip()
                    except Exception:
                        pass
    return teams


def get_mac_hardware_ids():
    hw_uuid = ""
    prov_udid = ""
    try:
        out = subprocess.check_output(
            ["system_profiler", "SPHardwareDataType"],
            text=True,
            stderr=subprocess.DEVNULL,
        )
        for line in out.splitlines():
            if "Hardware UUID:" in line:
                hw_uuid = line.split(":", 1)[1].strip().upper()
            elif "Provisioning UDID:" in line:
                prov_udid = line.split(":", 1)[1].strip().upper()
    except Exception:
        pass
    valid = set()
    for val in (prov_udid, hw_uuid):
        if val and set(val.replace("-", "")) != {"F"}:
            valid.add(val)
    return hw_uuid, prov_udid, valid


def pattern_matches(pattern, value):
    if not pattern or not value:
        return False
    if pattern == value:
        return True
    if pattern.endswith("*"):
        return value.startswith(pattern[:-1])
    return False


def resolve_explicit_identity(req, identities):
    if not req:
        return None, None
    req_upper = req.upper()
    for ident in identities:
        if ident["sha1"] == req_upper:
            return ident, None
    exact = [i for i in identities if i["name"] == req]
    if len(exact) == 1:
        return exact[0], None
    if len(exact) > 1:
        return None, f"ambiguous identity name {req!r} (pass exact 40-char SHA-1)"
    substr = [i for i in identities if req.lower() in i["name"].lower()]
    if len(substr) == 1:
        return substr[0], None
    if len(substr) > 1:
        return None, f"ambiguous identity match {req!r} (pass exact 40-char SHA-1)"
    return None, f"signing identity not found among valid codesigning identities: {req!r}"


def evaluate_profile(path, identities_by_sha1, mac_ids, now, req_bundle="", explicit_ident=None):
    info = {
        "path": str(path),
        "usable": False,
        "reasons": [],
        "is_macos": False,
        "name": "",
        "uuid": "",
        "platforms": [],
        "team_id": "",
        "app_id": "",
        "bundle_id": "",
        "resolved_app_id": "",
        "kag": [],
        "expires": "",
        "expires_ts": 0.0,
        "expired": False,
        "provisions_all": False,
        "device_count": 0,
        "device_match": False,
        "matched_identities": [],
        "selected_identity": None,
        "is_wildcard": False,
    }
    try:
        raw = subprocess.check_output(
            ["security", "cms", "-D", "-i", str(path)],
            stderr=subprocess.DEVNULL,
        )
        pl = plistlib.loads(raw)
    except Exception as e:
        info["reasons"].append(f"failed to decode CMS plist ({e})")
        return info

    platforms = list(pl.get("Platform", []))
    ent = pl.get("Entitlements", {})
    app_id = ent.get("com.apple.application-identifier") or ent.get("application-identifier") or ""
    team_id = ent.get("com.apple.developer.team-identifier") or (pl.get("TeamIdentifier") or [""])[0]
    kag = list(ent.get("keychain-access-groups", []))
    is_macos = ("OSX" in platforms) or ("macOS" in platforms) or (
        "com.apple.application-identifier" in ent and path.suffix == ".provisionprofile"
    )

    exp = pl.get("ExpirationDate")
    if exp is not None and exp.tzinfo is None:
        exp = exp.replace(tzinfo=datetime.timezone.utc)
    expired = (exp is None) or (exp <= now)

    prov_all = bool(pl.get("ProvisionsAllDevices", False))
    prov_devs = [str(d).upper() for d in pl.get("ProvisionedDevices", [])]
    device_match = prov_all or any(mid in prov_devs for mid in mac_ids)

    cert_sha1s = [hashlib.sha1(c).hexdigest().upper() for c in pl.get("DeveloperCertificates", [])]
    matched = [identities_by_sha1[h] for h in cert_sha1s if h in identities_by_sha1]

    info.update({
        "is_macos": is_macos,
        "name": pl.get("Name", ""),
        "uuid": pl.get("UUID", ""),
        "platforms": platforms,
        "team_id": team_id,
        "app_id": app_id,
        "kag": kag,
        "expires": exp.isoformat() if exp else "",
        "expires_ts": exp.timestamp() if exp else 0.0,
        "expired": expired,
        "provisions_all": prov_all,
        "device_count": len(prov_devs),
        "device_match": device_match,
        "matched_identities": matched,
        "is_wildcard": "*" in app_id,
    })

    reasons = []
    if not is_macos:
        reasons.append(f"not macOS platform ({','.join(platforms) or 'unknown'})")
    if expired:
        reasons.append(f"expired ({info['expires'] or 'missing ExpirationDate'})")
    if not device_match:
        reasons.append("this Mac UDID/UUID not provisioned")
    if not app_id or not team_id:
        reasons.append("missing application-identifier or team-identifier")

    bundle_id = ""
    resolved_app_id = ""
    if app_id and team_id:
        prefix = f"{team_id}."
        suffix = app_id[len(prefix):] if app_id.startswith(prefix) else app_id
        if req_bundle:
            candidate_app_id = f"{team_id}.{req_bundle}"
            if pattern_matches(app_id, candidate_app_id):
                bundle_id = req_bundle
                resolved_app_id = candidate_app_id
            else:
                reasons.append(f"app-id {app_id} does not match requested bundle-id {req_bundle}")
        elif suffix == "*":
            bundle_id = "com.prism.replaykeychain.harness"
            resolved_app_id = f"{team_id}.{bundle_id}"
        elif "*" in suffix:
            bundle_id = suffix.split("*", 1)[0] + "harness"
            resolved_app_id = f"{team_id}.{bundle_id}"
        else:
            bundle_id = suffix
            resolved_app_id = app_id

    info["bundle_id"] = bundle_id
    info["resolved_app_id"] = resolved_app_id

    if resolved_app_id:
        if not kag:
            reasons.append("profile lacks keychain-access-groups entitlement")
        elif not any(pattern_matches(g, resolved_app_id) for g in kag):
            reasons.append(f"keychain-access-groups {kag} does not authorize {resolved_app_id}")

    selected_identity = None
    if explicit_ident is not None:
        if explicit_ident["sha1"] in cert_sha1s:
            selected_identity = explicit_ident
        else:
            reasons.append(
                f"requested identity {explicit_ident['sha1'][:8]} not in profile DeveloperCertificates"
            )
    else:
        if matched:
            def ident_rank(ident):
                name = ident["name"]
                if prov_all:
                    pref = 0 if name.startswith("Developer ID Application:") else 1
                else:
                    pref = 0 if name.startswith("Apple Development:") else 1
                return (pref, ident["sha1"])
            selected_identity = sorted(matched, key=ident_rank)[0]
        else:
            reasons.append("no locally installed signing identity matches profile DeveloperCertificates")

    info["selected_identity"] = selected_identity
    info["reasons"] = reasons
    info["usable"] = (len(reasons) == 0)
    return info


def profile_priority(info):
    suffix = info["app_id"]
    team = info["team_id"]
    if team and suffix.startswith(team + "."):
        suffix = suffix[len(team) + 1:]
    if suffix == "com.mattfalconer.Prism":
        tier = 0
    elif suffix == "dev.lospi.Prism":
        tier = 1
    elif suffix in ("*", "com.mattfalconer.*", "dev.lospi.*") or "*" in suffix:
        tier = 2
    elif re.search(r"(widget|extension|quicklook|spotlight|safari|helper)", suffix, re.I):
        tier = 4
    else:
        tier = 3
    ident = info["selected_identity"]
    dev_pref = 0 if (ident and ident["name"].startswith("Apple Development:")) else 1
    return (0 if info["usable"] else 1, tier, dev_pref, -info["expires_ts"], info["path"])


identities = get_valid_identities()
identities_by_sha1 = {i["sha1"]: i for i in identities}
team_by_sha1 = get_cert_team_ids(set(identities_by_sha1.keys()))
hw_uuid, prov_udid, mac_ids = get_mac_hardware_ids()
now = datetime.datetime.now(datetime.timezone.utc)

explicit_ident = None
if req_identity:
    explicit_ident, err = resolve_explicit_identity(req_identity, identities)
    if err:
        sys.stderr.write(f"Error: {err}\n")
        sys.exit(2)

if mode == "resolve-explicit":
    p = pathlib.Path(explicit_profile)
    if not p.is_file():
        sys.stderr.write(f"Provisioning profile not found: {p}\n")
        sys.exit(2)
    info = evaluate_profile(p, identities_by_sha1, mac_ids, now, req_bundle, explicit_ident)
    if not info["usable"]:
        sys.stderr.write(f"Provisioning profile is not usable on this Mac: {p}\n")
        sys.stderr.write(f"  Name: {info['name'] or '<unknown>'}  AppID: {info['app_id'] or '<missing>'}\n")
        for r in info["reasons"]:
            sys.stderr.write(f"  - {r}\n")
        sys.exit(2)
    print(json.dumps({
        "path": info["path"],
        "name": info["name"],
        "uuid": info["uuid"],
        "team_id": info["team_id"],
        "bundle_id": info["bundle_id"],
        "resolved_app_id": info["resolved_app_id"],
        "identity_sha1": info["selected_identity"]["sha1"],
        "identity_name": info["selected_identity"]["name"],
        "expires": info["expires"],
    }))
    sys.exit(0)

# Scan standard local provisioning profile directories.
all_profiles = []
seen_paths = set()
for d in PROFILE_DIRS:
    if not d.is_dir():
        continue
    for p in sorted(d.iterdir()):
        if p.suffix not in (".provisionprofile", ".mobileprovision") or not p.is_file():
            continue
        rp = str(p.resolve())
        if rp in seen_paths:
            continue
        seen_paths.add(rp)
        all_profiles.append(evaluate_profile(p, identities_by_sha1, mac_ids, now, req_bundle, explicit_ident))

macos_profiles = sorted([p for p in all_profiles if p["is_macos"]], key=profile_priority)
usable_macos = [p for p in macos_profiles if p["usable"]]

if mode == "resolve-auto":
    if not usable_macos:
        sys.stderr.write("No usable locally installed macOS provisioning profile found for this Mac.\n")
        if req_bundle:
            sys.stderr.write(f"  Requested bundle-id filter: {req_bundle}\n")
        if not identities:
            sys.stderr.write("  No valid local codesigning identities were visible to security(1).\n")
        sys.stderr.write(f"  Scanned {len(macos_profiles)} macOS profile(s) ({len(all_profiles)} total).\n")
        for p in macos_profiles:
            sys.stderr.write(f"  - {p['app_id'] or p['path']}: {'; '.join(p['reasons'])}\n")
        sys.exit(2)
    chosen = usable_macos[0]
    print(json.dumps({
        "path": chosen["path"],
        "name": chosen["name"],
        "uuid": chosen["uuid"],
        "team_id": chosen["team_id"],
        "bundle_id": chosen["bundle_id"],
        "resolved_app_id": chosen["resolved_app_id"],
        "identity_sha1": chosen["selected_identity"]["sha1"],
        "identity_name": chosen["selected_identity"]["name"],
        "expires": chosen["expires"],
    }))
    sys.exit(0)

if mode == "list":
    print(f"Mac Hardware UUID:    {hw_uuid or '<unavailable>'}")
    print(f"Mac Provisioning UDID:{' ' + prov_udid if prov_udid else ' <unavailable>'}")
    print(f"Valid codesigning identities ({len(identities)}):")
    for ident in identities:
        team = team_by_sha1.get(ident["sha1"], "?")
        print(f"  - {ident['sha1']}  team={team}  {ident['name']}")

    def has_macos_app(suffix):
        return any(
            p["app_id"] == f"{p['team_id']}.{suffix}" or p["app_id"].endswith("." + suffix)
            for p in macos_profiles
        )

    macos_wildcards = [p for p in macos_profiles if p["is_wildcard"]]
    non_macos_interesting = [
        p for p in all_profiles
        if (not p["is_macos"]) and (p["is_wildcard"] or "prism" in p["app_id"].lower() or "prism" in p["name"].lower())
    ]

    print("")
    print("Target macOS profile check:")
    print(f"  com.mattfalconer.Prism: {'present' if has_macos_app('com.mattfalconer.Prism') else 'not installed'}")
    print(f"  dev.lospi.Prism:        {'present' if has_macos_app('dev.lospi.Prism') else 'not installed'}")
    print(f"  macOS wildcard (*):     {'present' if macos_wildcards else 'not installed'}")
    print(f"  Usable macOS profiles:  {len(usable_macos)} of {len(macos_profiles)}")

    print("")
    print(f"macOS provisioning profiles ({len(macos_profiles)}):")
    for p in macos_profiles:
        status = "USABLE" if p["usable"] else "UNUSABLE"
        print(f"  [{status}] {p['app_id'] or '<missing>'} — {p['name']}")
        print(f"    file:    {p['path']}")
        print(f"    team:    {p['team_id']}  expires: {p['expires']}  macMatch: {p['device_match']} (allDevices={p['provisions_all']})")
        if p["selected_identity"]:
            si = p["selected_identity"]
            print(f"    cert:    {si['sha1']} ({si['name']})")
        if p["reasons"]:
            print(f"    why not: {'; '.join(p['reasons'])}")

    if non_macos_interesting:
        print("")
        print("Non-macOS wildcard/Prism profiles (not usable for macOS apps):")
        for p in non_macos_interesting:
            print(f"  - {p['app_id']} ({','.join(p['platforms'])}) — {p['name']} [{pathlib.Path(p['path']).name}]")
    sys.exit(0)
PY
}

# Read-only profile/identity inspection requires no compilation or Keychain access.
if (( list_profiles == 1 )); then
  inspect_or_resolve_profiles "list" "" "$requested_bundle_id" "$explicit_identity"
  exit 0
fi

# Resolve and verify provisioning profile before compiling the Swift harness so
# missing/incompatible profiles fail fast.
resolved_profile_json=""
if (( auto_profile == 1 )); then
  resolved_profile_json=$(inspect_or_resolve_profiles "resolve-auto" "" "${requested_bundle_id:-dev.lospi.Prism}" "$explicit_identity")
elif [[ -n "$profile_path" ]]; then
  resolved_profile_json=$(inspect_or_resolve_profiles "resolve-explicit" "$profile_path" "$requested_bundle_id" "$explicit_identity")
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/replaykeychain.XXXXXX")
cleanup() {
  rm -rf "$work"
}
trap cleanup EXIT

run_uuid=$(uuidgen)
test_service="com.mattfalconer.Prism.ReplayVault.ephemeral-test.${run_uuid}"
test_account="ephemeral-master-key-${run_uuid}"

# Validate entitlements files exist and parse cleanly.
plutil -lint "$prod_entitlements" >/dev/null
if [[ -f "$replay_entitlements" ]]; then
  plutil -lint "$replay_entitlements" >/dev/null
fi

# Create an isolated copy of ReplayVault.swift with unique ephemeral service/account.
isolated_vault="$work/ReplayVault.isolated.swift"
python3 - "$vault_src" "$isolated_vault" "$test_service" "$test_account" <<'PY'
import pathlib, sys

src_path, dst_path, test_service, test_account = sys.argv[1:5]
text = pathlib.Path(src_path).read_text(encoding="utf-8")

replacements = [
    ('static let service = "com.mattfalconer.Prism.ReplayVault"',
     f'static let service = "{test_service}"'),
    ('static let account = "master-key-v1"',
     f'static let account = "{test_account}"'),
    ('add[kSecAttrLabel] = "Prism Instant Replay cache key"',
     'add[kSecAttrLabel] = "Prism Instant Replay ephemeral test key"'),
]

for old, new in replacements:
    count = text.count(old)
    if count != 1:
        sys.exit(f"Expected exactly 1 occurrence of {old!r}, found {count}")
    text = text.replace(old, new, 1)

# Hard safety guard: production identifiers must not appear anywhere in the compiled copy.
for forbidden in ('"com.mattfalconer.Prism.ReplayVault"', '"master-key-v1"'):
    if forbidden in text:
        sys.exit(f"Safety check failed: forbidden production literal {forbidden} still present")

pathlib.Path(dst_path).write_text(text, encoding="utf-8")
PY

echo "▸ Building isolated ReplayKeychain harness (ephemeral service: $test_service)"
mkdir -p "$work/modcache" "$work/bin"
swiftc -O -swift-version 6 \
  -default-isolation MainActor \
  -enable-upcoming-feature NonisolatedNonsendingByDefault \
  -enable-upcoming-feature InferIsolatedConformances \
  -warnings-as-errors \
  -module-cache-path "$work/modcache" \
  -module-name ReplayKeychainHarness \
  "$isolated_vault" \
  "$here/main.swift" \
  -o "$work/bin/ReplayKeychainHarness"

make_app_bundle() {
  local name="$1"
  local bundle_id="$2"
  local app="$work/apps/${name}.app"
  rm -rf "$app"
  mkdir -p "$app/Contents/MacOS"
  cp "$work/bin/ReplayKeychainHarness" "$app/Contents/MacOS/ReplayKeychainHarness"
  cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>ReplayKeychainHarness</string>
  <key>CFBundleIdentifier</key><string>${bundle_id}</string>
  <key>CFBundleName</key><string>${name}</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
</dict>
</plist>
PLIST
  echo "$app"
}

render_replay_entitlements() {
  local dst="$1"
  local team_prefix="$2"
  local bundle_id="$3"
  local template="$replay_entitlements"
  if [[ ! -f "$template" ]]; then
    cat > "$dst" <<ENT
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>com.apple.security.automation.apple-events</key>
  <true/>
  <key>keychain-access-groups</key>
  <array>
    <string>${team_prefix}${bundle_id}</string>
  </array>
</dict>
</plist>
ENT
    return
  fi
  python3 - "$template" "$dst" "$team_prefix" "$bundle_id" <<'PY'
import pathlib, sys
src, dst, prefix, bid = sys.argv[1:5]
text = pathlib.Path(src).read_text(encoding="utf-8")
text = text.replace("$(AppIdentifierPrefix)", prefix).replace("$(PRODUCT_BUNDLE_IDENTIFIER)", bid)
pathlib.Path(dst).write_text(text, encoding="utf-8")
PY
  plutil -lint "$dst" >/dev/null
}

write_appgroups_entitlements() {
  local dst="$1"
  local group_id="$2"
  cat > "$dst" <<ENT
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>com.apple.security.automation.apple-events</key>
  <true/>
  <key>com.apple.security.application-groups</key>
  <array>
    <string>${group_id}</string>
  </array>
</dict>
</plist>
ENT
}

cert_team_id() {
  local hash="$1"
  security find-certificate -a -Z -p 2>/dev/null \
    | awk -v h="$hash" '/SHA-1 hash:/{f=($3==h)} f && /-----BEGIN/,/-----END/' \
    | openssl x509 -noout -subject 2>/dev/null \
    | sed -n 's/.*OU=\([^,\/]*\).*/\1/p' | head -n 1
}

run_expect_fail_closed_case() {
  local label="$1"
  local identity="$2"
  local entitlements="$3"
  local extra_flags="$4"
  local bundle_id="$5"

  echo ""
  echo "=== Case: $label ==="
  local app
  app=$(make_app_bundle "$label" "$bundle_id")
  if [[ -n "$extra_flags" ]]; then
    codesign -f -s "$identity" ${=extra_flags} --entitlements "$entitlements" "$app" >/dev/null 2>&1
  else
    codesign -f -s "$identity" --entitlements "$entitlements" "$app" >/dev/null 2>&1
  fi
  codesign --verify --deep --strict "$app"
  "$app/Contents/MacOS/ReplayKeychainHarness" \
    --expect-fail-closed \
    --service "$test_service" \
    --account "$test_account"
}

run_expect_amfi_kill_case() {
  local label="$1"
  local identity="$2"
  local entitlements="$3"
  local extra_flags="$4"
  local bundle_id="$5"

  echo ""
  echo "=== Case: $label ==="
  local app
  app=$(make_app_bundle "$label" "$bundle_id")
  if [[ -n "$extra_flags" ]]; then
    codesign -f -s "$identity" ${=extra_flags} --entitlements "$entitlements" "$app" >/dev/null 2>&1
  else
    codesign -f -s "$identity" --entitlements "$entitlements" "$app" >/dev/null 2>&1
  fi
  codesign --verify --deep --strict "$app"
  set +e
  "$app/Contents/MacOS/ReplayKeychainHarness" \
    --expect-fail-closed \
    --service "$test_service" \
    --account "$test_account" >/dev/null 2>&1
  local rc=$?
  set -e
  if (( rc == 137 )); then
    echo "  observed launch termination: exit=137 (SIGKILL from AMFI — restricted entitlement without matching provisioning profile)"
    echo "  ✓ verified AMFI rejects unprofiled keychain-access-groups"
  else
    echo "  ✗ expected AMFI SIGKILL (exit=137), got exit=$rc" >&2
    return 1
  fi
}

# Mode 1: Profile-backed full device-only Keychain verification (--profile or --auto-profile).
if [[ -n "$resolved_profile_json" ]]; then
  eval "$(python3 - "$resolved_profile_json" <<'PY'
import json, shlex, sys
d = json.loads(sys.argv[1])
for k, v in d.items():
    print(f"profile_{k}={shlex.quote(str(v))}")
PY
)"

  ent="$work/profiled.entitlements"
  render_replay_entitlements "$ent" "${profile_team_id}." "$profile_bundle_id"
  /usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string ${profile_resolved_app_id}" "$ent"
  /usr/libexec/PlistBuddy -c "Add :com.apple.developer.team-identifier string ${profile_team_id}" "$ent"
  plutil -lint "$ent" >/dev/null

  echo ""
  echo "=== Profile-backed device-only Keychain verification ==="
  echo "  profile=$profile_name ($profile_uuid)"
  echo "  path=$profile_path"
  echo "  team=$profile_team_id bundleId=$profile_bundle_id expires=$profile_expires"
  echo "  identity=$profile_identity_sha1 ($profile_identity_name)"
  app=$(make_app_bundle "profiled-replay-vault" "$profile_bundle_id")
  cp "$profile_path" "$app/Contents/embedded.provisionprofile"
  if ! codesign_err=$(codesign -f -s "$profile_identity_sha1" --options runtime --entitlements "$ent" "$app" 2>&1); then
    echo "$codesign_err" >&2
    exit 1
  fi
  codesign --verify --deep --strict "$app"
  "$app/Contents/MacOS/ReplayKeychainHarness" \
    --verify-device-only \
    --service "$test_service" \
    --account "$test_account" \
    --expected-access-group "$profile_resolved_app_id"
  echo ""
  echo "✓ Profile-backed device-only Keychain verification passed"
  exit 0
fi

# Mode 2: Local ad-hoc signing verification (no credentials, no external provisioning).
adhoc_kag="$work/adhoc-kag.entitlements"
render_replay_entitlements "$adhoc_kag" "" "com.prism.replaykeychain.adhoc-kag"

adhoc_ag="$work/adhoc-appgroups.entitlements"
write_appgroups_entitlements "$adhoc_ag" "com.prism.replaykeychain.adhoc-appgroups"

run_expect_fail_closed_case \
  "adhoc-prism-entitlements" \
  "-" \
  "$prod_entitlements" \
  "" \
  "com.prism.replaykeychain.adhoc-prism"

run_expect_amfi_kill_case \
  "adhoc-keychain-access-groups" \
  "-" \
  "$adhoc_kag" \
  "" \
  "com.prism.replaykeychain.adhoc-kag"

run_expect_fail_closed_case \
  "adhoc-application-groups" \
  "-" \
  "$adhoc_ag" \
  "" \
  "com.prism.replaykeychain.adhoc-appgroups"

# Optional: diagnose locally installed Apple Development / Developer ID certificates (still no provisioning profiles).
if (( diagnose_local == 1 )) || [[ -n "$explicit_identity" ]]; then
  typeset -a identities_to_test
  if [[ -n "$explicit_identity" ]]; then
    identities_to_test=("$explicit_identity")
  else
    dev_hash=$(security find-identity -v -p codesigning 2>/dev/null | awk '/"Apple Development:/{print $2; exit}')
    devid_hash=$(security find-identity -v -p codesigning 2>/dev/null | awk '/"Developer ID Application:/{print $2; exit}')
    [[ -n "$dev_hash" ]] && identities_to_test+=("$dev_hash")
    [[ -n "$devid_hash" ]] && identities_to_test+=("$devid_hash")
  fi

  if (( ${#identities_to_test[@]} == 0 )); then
    echo ""
    echo "ℹ No local Apple Development or Developer ID Application identities found."
  fi

  for id_hash in "${identities_to_test[@]}"; do
    team=$(cert_team_id "$id_hash")
    [[ -n "$team" ]] || team="UNKNOWNTEAM"
    short=${id_hash[1,8]}

    ent_kag="$work/local-${short}-kag.entitlements"
    render_replay_entitlements "$ent_kag" "${team}." "com.prism.replaykeychain.local-${short}-kag"

    ent_ag="$work/local-${short}-ag.entitlements"
    write_appgroups_entitlements "$ent_ag" "${team}.com.prism.replaykeychain.local-${short}-ag"

    run_expect_fail_closed_case \
      "local-${short}-prism-entitlements" \
      "$id_hash" \
      "$prod_entitlements" \
      "--options runtime" \
      "com.prism.replaykeychain.local-${short}-prism"

    run_expect_fail_closed_case \
      "local-${short}-application-groups" \
      "$id_hash" \
      "$ent_ag" \
      "--options runtime" \
      "com.prism.replaykeychain.local-${short}-ag"

    run_expect_amfi_kill_case \
      "local-${short}-keychain-access-groups" \
      "$id_hash" \
      "$ent_kag" \
      "--options runtime" \
      "com.prism.replaykeychain.local-${short}-kag"
  done
fi

echo ""
echo "✓ Local ReplayKeychain fail-closed & signing-feasibility checks passed."
echo "  Note: Full device-only Data Protection Keychain storage on macOS requires an embedded"
echo "  provisioning profile authorizing keychain-access-groups / com.apple.application-identifier."
echo "  Run with --list-profiles to inspect local profiles, --auto-profile to auto-discover,"
echo "  or --profile /path/to/profile.provisionprofile to execute end-to-end key persistence checks."
