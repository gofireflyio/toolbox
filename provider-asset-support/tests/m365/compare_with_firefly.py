#!/usr/bin/env python3
"""Maintainer check: compare firefly_m365_asset_count.ps1 output with a Firefly inventory.

Run the script with -ShowItems against a tenant that is connected to Firefly,
then compare its items CSV with Firefly's inventory, asset by asset:

  FIREFLY_ACCESS_KEY=... FIREFLY_SECRET_KEY=... \
    python3 compare_with_firefly.py --items firefly_m365_asset_items_<stamp>.csv [--tenant <m365 tenant id>]
  python3 compare_with_firefly.py --firefly-only      # just print what Firefly has
  python3 compare_with_firefly.py --items ... --only entra   # one service

Firefly assets are matched to the tenant through their ARN
(arn:<teams|exo|azuread>::global:<tenant>:<type>/<id>) and to the script's items
by resource ID or name. Exits 1 if any type differs.
"""
import argparse
import collections
import csv
import json
import os
import sys
import urllib.request

TEAMS = """acs_federation_configuration app_permission_policy app_setup_policy calling_line_identity
calling_policy channels_policy client_configuration emergency_call_routing_policy emergency_calling_policy
external_access_configuration guest_calling_configuration guest_meeting_configuration guest_messaging_configuration
ip_phone_policy meeting_broadcast_configuration meeting_broadcast_policy meeting_configuration meeting_policy
messaging_configuration messaging_policy mobility_policy online_voice_route online_voice_routing_policy
template_permission_policy tenant_dial_plan translation_rule update_management_policy upgrade_configuration
video_interop_service_policy""".split()
EXO = """accepted_domain anti_phish_policy anti_phish_rule hosted_content_filter_policy hosted_content_filter_rule
hosted_outbound_spam_filter_policy inbound_connector journal_rule malware_filter_policy organization_config
outbound_connector remote_domain retention_policy retention_policy_tag role_group safe_attachment_policy
safe_attachment_rule safe_links_policy safe_links_rule transport_rule""".split()
AZUREAD = """access_package access_package_assignment_policy access_package_catalog access_package_catalog_role_assignment
access_package_resource_catalog_association access_package_resource_package_association administrative_unit
administrative_unit_member administrative_unit_role_member app_role_assignment application application_certificate
application_federated_identity_credential application_owner application_password application_registration
authentication_strength_policy claims_mapping_policy client_config conditional_access_policy custom_directory_role
directory_role directory_role_assignment directory_role_eligibility_schedule_request directory_role_member domains
group group_license group_member group_role_management_policy named_location
privileged_access_group_assignment_schedule privileged_access_group_eligibility_schedule service_principal
service_principal_certificate service_principal_claims_mapping_policy_assignment
service_principal_delegated_permission_grant service_principal_password user user_license""".split()
TYPES = ["teams_" + t for t in TEAMS] + ["exo_" + t for t in EXO] + ["azuread_" + t for t in AZUREAD]
SERVICES = (("teams", "teams_"), ("exo", "exo_"), ("entra", "azuread_"))


def post(url, body, token=None):
    req = urllib.request.Request(url, data=json.dumps(body).encode(), method="POST",
                                 headers={"Content-Type": "application/json"})
    if token:
        req.add_header("Authorization", f"Bearer {token}")
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.load(r)


def firefly_assets(api):
    key, secret = os.environ.get("FIREFLY_ACCESS_KEY"), os.environ.get("FIREFLY_SECRET_KEY")
    if not key or not secret:
        sys.exit("Set FIREFLY_ACCESS_KEY and FIREFLY_SECRET_KEY")
    token = post(f"{api}/v2/login", {"accessKey": key, "secretKey": secret})["accessToken"]
    out, after = [], None
    while True:
        body = {"size": 1000, "filters": {"assetTypes": TYPES}}
        if after:
            body["afterKey"] = after
        page = post(f"{api}/v2/api/inventory", body, token)
        objs = page.get("responseObjects") or []
        out += objs
        after = page.get("afterKey")
        if not objs or not after or len(out) >= page.get("totalObjects", 0):
            return out


def arn_resource_id(arn):
    # arn:<svc>::global:<tenant>:<arnType>/<resource id, may contain "/">
    parts = (arn or "").split(":", 5)
    return parts[5].partition("/")[2] if len(parts) > 5 else ""


def tenant_of(arn):
    parts = (arn or "").split(":")
    return parts[4] if len(parts) > 4 else ""


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--items", help="items CSV written by the script with -ShowItems")
    ap.add_argument("--tenant", help="M365 tenant ID to compare (default: the only one in Firefly)")
    ap.add_argument("--firefly-only", action="store_true")
    ap.add_argument("--only", choices=[name for name, _ in SERVICES], help="compare one service only")
    ap.add_argument("--api", default="https://api.firefly.ai")
    a = ap.parse_args()

    assets = firefly_assets(a.api)
    tenants = collections.Counter(tenant_of(x.get("arn")) for x in assets)
    tenant = a.tenant or (tenants.most_common(1)[0][0] if tenants else "")
    if len(tenants) > 1 and not a.tenant:
        print(f"NOTE: Firefly has several M365 tenants {dict(tenants)}; comparing {tenant}. Use --tenant.")
    ff = collections.defaultdict(set)        # one key per Firefly asset (its resource id)
    ff_alias = collections.defaultdict(dict)  # name or resource id -> that key
    for x in assets:
        if tenant_of(x.get("arn")) == tenant:
            key = arn_resource_id(x.get("arn")).lower() or x["name"].lower()
            ff[x["assetType"]].add(key)
            for alias in (key, (x.get("name") or "").lower()):
                ff_alias[x["assetType"]].setdefault(alias, key)

    m365 = collections.defaultdict(set)
    if a.items:
        with open(a.items, newline="", encoding="utf-8-sig") as f:
            for row in csv.DictReader(f):
                m365[row["TerraformType"]].add(row["Identity"].lower())

    print(f"Tenant {tenant}")
    print(f"{'type':46} {'script':>7} {'firefly':>8} {'diff':>5}")
    totals = collections.Counter()
    mismatches = []
    types = [t for t in TYPES if not a.only or t.startswith(dict(SERVICES)[a.only])]
    for t in types:
        s, f = len(m365[t]), len(ff[t])
        svc = next(name for name, prefix in SERVICES if t.startswith(prefix))
        totals[svc + "_script"] += s
        totals[svc + "_firefly"] += f
        if a.firefly_only:
            print(f"{t:46} {'':>7} {f:8}")
            continue
        flag = "" if s == f else "  <--"
        print(f"{t:46} {s:7} {f:8} {s - f:5}{flag}")
        matched = {ff_alias[t][i] for i in m365[t] if i in ff_alias[t]}
        only_script = {i for i in m365[t] if i not in ff_alias[t]}
        only_ff = ff[t] - matched
        if only_script or only_ff:
            mismatches.append((t, sorted(only_script), sorted(only_ff)))
    for svc, _ in SERVICES:
        print(f"{svc + ' subtotal':46} {totals[svc + '_script']:7} {totals[svc + '_firefly']:8}")
    print(f"{'TOTAL':46} {sum(totals[s + '_script'] for s, _ in SERVICES):7} "
          f"{sum(totals[s + '_firefly'] for s, _ in SERVICES):8}")
    for t, s_only, f_only in mismatches:
        print(f"\n{t}")
        for i in s_only:
            print(f"  only in M365 (script): {i}")
        for i in f_only:
            print(f"  only in Firefly:       {i}")
    sys.exit(1 if mismatches else 0)


if __name__ == "__main__":
    main()
