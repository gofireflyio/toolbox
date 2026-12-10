# Provider Asset Support

Reference material and tooling for **which cloud resource types Firefly supports**,
and for **estimating how many supported assets** you have in your cloud or
Microsoft 365 tenant. The
supported-type lists are generated from Firefly's provider documentation and
refreshed every two weeks.

## Contents

```
provider-asset-support/
├── pdfs/                         Lists of supported types, one per cloud (auto-generated)
│   ├── Firefly-Supported-AWS-Resource-Types.pdf
│   ├── Firefly-Supported-Azure-Resource-Types.pdf
│   └── Firefly-Supported-GCP-Resource-Types.pdf
├── scripts/                      Read-only asset-count scripts you run in your own cloud
│   ├── firefly_aws_asset_count.sh
│   ├── firefly_azure_asset_count.sh
│   ├── firefly_gcp_asset_count.sh
│   └── firefly_m365_asset_count.ps1   Microsoft 365: Teams, Exchange Online, Entra ID (PowerShell)
├── tests/m365/                   Offline unit test + Firefly-inventory comparison for the M365 script
├── supported-types/              Machine-readable supported-type lists (auto-synced)
│   ├── aws.txt   ├── azure.txt   └── gcp.txt
└── monitor/                      Automation that keeps the above in sync
    ├── check_provider_pages.py   provider docs -> supported-types/ + baseline + PR report
    ├── render_pdfs.py            baseline -> branded pdfs/ (deterministic, needs reportlab)
    ├── script_coverage.py        keeps each script's type lists in step with supported-types/
    ├── assets/                   Firefly logos used by the PDFs
    └── providers.baseline.json
```

## The asset-count scripts

Each script is **read-only** — it only calls list/describe/query APIs — and prints a
per-type breakdown, a grand total, and a CSV. Each one aims to match what Firefly will
show in its inventory for the same scope, including child/config resources Firefly
tracks as their own assets (security group rules, S3 bucket settings, IAM bindings,
storage containers, ...) and cloud-created defaults Firefly also inventories (default
VPCs and NACLs, default event buses, managed parameter groups, `master` SQL databases).

The scripts run entirely on your machine with your own cloud CLI credentials. They
make no changes and send nothing to Firefly; you choose what output, if any, to share.

The AWS script calls each service's own Describe/List API in every enabled region
(about 300 types; global services such as IAM, S3, Route 53 and CloudFront once),
several regions in parallel (`-j`). Where a call is denied, it falls back to AWS Config
for regions where a recorder is on, and lists the denied services at the end. `-C`
uses AWS Config only and `-a` an org-wide Config aggregator; both are lower bounds,
since Config records only some types and only in regions with a recorder.

The Azure script also queries the `AuthorizationResources`, `PolicyResources`,
`RecoveryServicesResources` and `DnsResources` tables (role assignments, policy
assignments/exemptions/definitions, Azure Backup items, private DNS records), counts
child config embedded in parent resources (subnets, NSG rules, LB rules/probes/pools,
VNet peerings, Key Vault access policies, ...), and splits Linux/Windows VMs and
VMSS, web/function/Logic App Standard apps and AI Foundry hubs/projects. Child
resources Resource Graph does not return (storage containers/shares/queues/tables,
Cosmos DB databases/containers, Service Bus and Event Hubs entities, Key Vault secrets,
SQL auditing policies, Front Door origins/routes/rules, diagnostic settings, PIM
eligible assignments) are read with ARM GETs through the ARM batch API; `-q` skips them.

The GCP script also lists asset types the search API does not return (`gcloud asset
list`), counts project and bucket IAM members, bucket IAM bindings and policies, and
Cloud Function IAM policies (`gcloud asset search-all-iam-policies`, covered by
`roles/cloudasset.viewer`), and splits regional vs global/zonal compute resources by
location. Per project it also reads bucket ACL entries, HMAC keys, Cloud SQL databases
and (when `asset list` is not permitted) workload identity pools from their own APIs.

The Microsoft 365 script (PowerShell) counts the 89 Microsoft 365 types Firefly
supports: Microsoft Teams (29, provider `teams`), Exchange Online (20, `exo`) and
Entra ID (40, `azuread`). It makes the same read calls Firefly makes when it scans a
tenant: one `Get-*` cmdlet per Teams and Exchange Online type, and Microsoft Graph
v1.0 for Entra ID, including the links Firefly records as their own assets (group
members, application owners, directory role members, application and service
principal secrets and certificates, app role assignments, directly assigned
licenses). Each service runs in its own PowerShell process, because the Microsoft
modules cannot share one session. Built-in policies are counted too (`Global`,
`Tag:Default`, ...), since Firefly inventories them. Types Firefly cannot import
today are shown but left out of the total, and the Defender for Office 365 types
(Safe Links, Safe Attachments) count as 0 in tenants without that license. It signs in
interactively by default (a device code for Teams on macOS/Linux), or app-only with a
certificate or client secret; the script header lists the permissions for each.

Every Bash script prints how many of the supported types it can count. Types counted from
the inventory service are in the script's `MAP`, types counted by a direct API call in
`API_COUNTED` (a type can be in both: the API count wins and the inventory service is
the fallback), types recorded under another type's row in `COUNTED_AS_OTHER`, and the
few it cannot count in `NOT_COUNTABLE` (`-v` lists them). Every supported type is in at
least one of these.

| Cloud | Data source | Prereqs | Scope |
|-------|-------------|---------|-------|
| AWS   | Service Describe/List APIs, AWS Config as fallback | `aws` v2, `jq`; `ReadOnlyAccess` managed policy | one account, all or chosen regions (or `-a` Config aggregator) |
| Azure | Azure Resource Graph + ARM GETs (batched) | `az` (logged in), `jq`, `curl`; `Reader` role | subscriptions or a management group |
| GCP   | Cloud Asset Inventory + per-project APIs  | `gcloud`; `cloudasset.googleapis.com` enabled; `roles/cloudasset.viewer` + `roles/viewer` | project / folder / organization |
| Microsoft 365 | Teams and Exchange Online PowerShell, Microsoft Graph | PowerShell 7+ (or 5.1); `MicrosoftTeams`, `ExchangeOnlineManagement`, `Microsoft.Graph.Authentication` (offered for install); Global Reader | one tenant |

```bash
# AWS  – all enabled regions in the current account (-p PROFILE, -r "REGIONS", -j PARALLEL)
./scripts/firefly_aws_asset_count.sh

# Azure – all accessible subscriptions (or -s SUB_ID, or -m MGMT_GROUP)
./scripts/firefly_azure_asset_count.sh

# GCP  – a project (or -f FOLDER_ID, or -o ORG_ID)
./scripts/firefly_gcp_asset_count.sh -p my-project
```

```powershell
# Microsoft 365 – Teams, Exchange Online and Entra ID (or -Services Entra; -ShowItems lists every object)
./scripts/firefly_m365_asset_count.ps1
# Windows, if the downloaded file is blocked by the execution policy:
pwsh -ExecutionPolicy Bypass -File .\scripts\firefly_m365_asset_count.ps1
```

Each Bash script supports `-h` for full usage; for the PowerShell script run
`Get-Help ./scripts/firefly_m365_asset_count.ps1 -Detailed`.

### Script version (Microsoft 365)

The M365 script has a release version. It prints it at the top of every run, writes it
to the CSV's `ToolVersion` column, and `-Version` prints it alone, so a shared result
shows which release produced it. Bump `$ScriptVersion` and the version history in the
script header with every change to what it counts.

## How maintenance works

The supported-type lists grow as Firefly increases coverage. A GitHub Action
(`.github/workflows/sync-provider-support.yml`) keeps this folder in step:

- **Every 2 weeks** (1st & 15th, 08:00 UTC — also runnable on demand from the Actions tab)
  it reads the three provider documentation pages, rewrites `supported-types/*.txt` and
  `monitor/providers.baseline.json`, and **regenerates the three PDFs** from those lists.
- It also **updates the asset-count scripts** (`monitor/script_coverage.py`):
  - Types removed from the provider docs are removed from the scripts automatically.
  - New types need their cloud-native inventory type (e.g.
    `microsoft.compute/virtualmachines`), which the provider docs do not give. If the
    `ANTHROPIC_API_KEY` secret is set, a Claude step looks each one up in the cloud's
    official type list (AWS Config `ResourceType` enum, Azure Resource Graph type
    reference, Cloud Asset Inventory supported types) and adds it to the script's
    `MAP`, `COUNTED_AS_OTHER` or `NOT_COUNTABLE`.
  - The edit is kept only if every script still passes `bash -n` and every new `MAP`
    key is on the official list; otherwise it is reverted.
  - Anything still unclassified, and any `MAP` key that is not an official type, is
    listed under **Asset-count script coverage** in the PR. Review the `scripts/` diff
    before merging.
- If anything changed it **opens/updates a PR** for the maintainers whose description
  lists the added/removed types vs `main` and a checklist of script follow-ups. If nothing
  changed, it does nothing — no PR.
- If a sync PR is already open, the next run **builds on top of that branch** (no
  force-push), so anything you commit to it is kept, and the PR description is refreshed.
- **Safety guard:** if a provider page parses to 0 types or shrinks by more than 20%, the
  run fails without touching anything — that usually means the page format changed. If a
  large removal is real, re-run it from the Actions tab with **allow_shrink**.

Note: the asset-count scripts do **not** read `supported-types/*.txt`; their `MAP` is the
list of what they count. The sync job covers the AWS, Azure and GCP scripts only; the
Microsoft 365 script's type lists are maintained by hand, and
`tests/m365/compare_with_firefly.py` checks its output against a connected tenant's
Firefly inventory, asset by asset. The `.txt` lists feed the PDFs and the PR report.

### Setup (one-time)

The workflow uses these repository secrets (Settings → Secrets and variables → Actions);
the first two are required:

| Secret | Value |
|--------|-------|
| `CONFLUENCE_EMAIL`     | an Atlassian account email with read access to the provider pages |
| `CONFLUENCE_API_TOKEN` | an API token for that account (id.atlassian.com → API tokens) |
| `ANTHROPIC_API_KEY`    | optional: lets the job classify new types in the scripts (without it they stay on the PR checklist) |

> Repository secrets are encrypted and are **never** exposed to forks, PRs, or logs —
> safe to set even though this repo is public.

Also enable **Settings → Actions → General → Workflow permissions →
"Allow GitHub Actions to create and approve pull requests"** so the job can open the PR.

To refresh the lists and PDFs locally (e.g. to seed or test):

```bash
pip install reportlab==4.2.5 pillow==13.0.0
CONFLUENCE_EMAIL=you@example.com CONFLUENCE_API_TOKEN=<token> \
  python3 monitor/check_provider_pages.py
python3 monitor/render_pdfs.py
python3 monitor/script_coverage.py --check   # every supported type classified in its script?
```
