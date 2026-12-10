<#
=============================================================================
 Firefly - Microsoft 365 Supported Asset Count                 version 1.0.0
=============================================================================
 Counts the Microsoft 365 configuration objects that Firefly supports, so you
 can size an environment BEFORE connecting it to Firefly:

   - Microsoft Teams  (29 Terraform types, provider "teams")
   - Exchange Online  (20 Terraform types, provider "exo")
   - Entra ID         (40 Terraform types, provider "azuread")

 READ-ONLY: the script only runs Get-* cmdlets and Microsoft Graph GET
 requests. It changes nothing in the tenant and sends nothing anywhere;
 results stay on this machine.

 HOW IT WORKS
   1. Connects to Microsoft Teams (MicrosoftTeams module), Exchange Online
      (ExchangeOnlineManagement module) and Entra ID (Microsoft Graph, via the
      Microsoft.Graph.Authentication module).
   2. Makes the same read calls Firefly makes when it scans the tenant (one
      Get-* cmdlet or Graph collection per Firefly-supported type):
        - tenant-wide configurations (Identity "Global", or the Exchange
          organization config) count as 1
        - policy / rule / route collections count every instance, built-in
          ones included (e.g. Global, Tag:Default, Tag:AllOn ...), because
          Firefly inventories those too
        - Entra child objects count one per link, as Firefly records them:
          each group membership, app owner, role member, app secret /
          certificate, app role assignment and directly assigned license
   3. Prints a per-type breakdown + subtotals + grand total, and writes a CSV.
      Types Firefly lists but cannot import into its inventory today are
      shown separately and left out of the total.

   Each service is counted in its own PowerShell process: the Microsoft
   modules ship clashing versions of the same sign-in library and cannot be
   loaded into one session. You may be asked to sign in once per service.

 REQUIREMENTS
   - PowerShell 7+ (recommended) or Windows PowerShell 5.1
   - Modules (the script offers to install them for the current user):
       Install-Module MicrosoftTeams           -Scope CurrentUser
       Install-Module ExchangeOnlineManagement -Scope CurrentUser
       Install-Module Microsoft.Graph.Authentication -Scope CurrentUser
   - A read-capable admin role:
       Teams:            Teams Administrator, or Global Reader
       Exchange Online:  Global Reader, or View-Only Organization Management
                         (+ Security Reader for the Defender Safe Links /
                          Safe Attachments types)
       Entra ID:         Global Reader. The first sign-in asks for consent to
                         read-only Graph scopes (Directory, Policy, role
                         management, entitlement management, PIM for groups);
                         if the tenant restricts user consent, a Global Admin
                         or Privileged Role Admin approves it once.

 USAGE
   ./firefly_m365_asset_count.ps1                         # interactive admin sign-in, all three services
   ./firefly_m365_asset_count.ps1 -Services Entra         # only Entra ID (also: Teams, Exchange)
   ./firefly_m365_asset_count.ps1 -DeviceCode             # sign in with a device code (no local browser)
                                                          # (macOS/Linux: Teams always uses a device code)
   ./firefly_m365_asset_count.ps1 -ShowItems              # also list every object counted (+ items CSV)

   App-only (unattended), with an Entra app registration:
   ./firefly_m365_asset_count.ps1 -TenantId <guid> -ClientId <guid> `
       -CertificateThumbprint <thumbprint> -Organization contoso.onmicrosoft.com
   ./firefly_m365_asset_count.ps1 -TenantId <guid> -ClientId <guid> `
       -ClientSecret $env:M365_CLIENT_SECRET -Organization contoso.onmicrosoft.com
     (app-only needs the Entra role above assigned to the app; Exchange also
      needs the Office 365 Exchange Online "Exchange.ManageAsApp" permission;
      Entra needs Microsoft Graph application permissions Directory.Read.All,
      Policy.Read.All, RoleManagement.Read.Directory,
      EntitlementManagement.Read.All, PrivilegedAccess.Read.AzureADGroup and
      RoleManagementPolicy.Read.AzureADGroup)

   ./firefly_m365_asset_count.ps1 -Version                # print the script version and exit

   Run "Get-Help ./firefly_m365_asset_count.ps1 -Detailed" for all parameters.

 VERSION
   The version is printed at the top of every run and saved in the CSV
   (ToolVersion column), so a shared result shows which release produced it.
   Bump $ScriptVersion (and this history) with every change to the counting.

   1.0.0  2026-12-10  First release: Teams (29 types), Exchange Online (20),
                      Entra ID (40).
=============================================================================
#>

<#
.SYNOPSIS
Counts the Microsoft Teams, Exchange Online and Entra ID objects that Firefly supports (read-only).

.PARAMETER Services
Which workloads to count: Teams, Exchange, Entra (default: all three).

.PARAMETER TenantId
Entra tenant ID (GUID). Optional for interactive sign-in; required for app-only.

.PARAMETER ClientId
App registration (client) ID for app-only sign-in.

.PARAMETER CertificateThumbprint
Thumbprint of a certificate in the local store, for app-only sign-in.

.PARAMETER ClientSecret
Client secret for app-only sign-in. Prefer the M365_CLIENT_SECRET environment
variable over typing it on the command line.

.PARAMETER Organization
The tenant's initial domain (contoso.onmicrosoft.com). Needed for Exchange
Online app-only sign-in; resolved automatically when the app can read Graph
/organization.

.PARAMETER DeviceCode
Interactive sign-in with a device code instead of a browser pop-up.

.PARAMETER ShowItems
Also print every counted object (type + identity) and write an items CSV.

.PARAMETER OutDir
Folder for the CSV files. Default: the current folder.

.PARAMETER NoInstall
Never offer to install missing modules; fail instead.

.PARAMETER Version
Print the script version and exit.

.NOTES
Version 1.0.0
#>
[CmdletBinding()]
param(
    # Teams, Exchange, Entra; a comma-separated string works too (pwsh -File passes "Teams,Entra" as one value)
    [string[]] $Services = @('Teams', 'Exchange', 'Entra'),
    [string]   $TenantId = $env:M365_TENANT_ID,
    [string]   $ClientId = $env:M365_CLIENT_ID,
    [string]   $CertificateThumbprint,
    [string]   $ClientSecret = $env:M365_CLIENT_SECRET,
    [string]   $Organization = $env:M365_ORGANIZATION,
    [switch]   $DeviceCode,
    [switch]   $ShowItems,
    [string]   $OutDir = (Get-Location).Path,
    [switch]   $NoInstall,
    [switch]   $Version,
    # Internal: set when the script re-runs itself to count one service.
    [Parameter(DontShow)]
    [string]   $WorkerOutput
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

# Release version: printed on every run and written to the CSV. Keep in step
# with the VERSION history in the header.
$ScriptVersion = '1.0.0'
if ($Version) {
    Write-Output "firefly_m365_asset_count.ps1 version $ScriptVersion"
    exit 0
}

$AllServices = @('Teams', 'Exchange', 'Entra')
$Services = @(foreach ($name in @($Services -split ',')) {
    $name = $name.Trim()
    if (-not $name) { continue }
    $match = $AllServices | Where-Object { $_ -eq $name }
    if (-not $match) { throw "Unknown service '$name'. Use one or more of: $($AllServices -join ', ')" }
    $match
} ) | Select-Object -Unique
if (@($Services).Count -eq 0) { $Services = $AllServices }

# -----------------------------------------------------------------------------
# Firefly-supported types -> read cmdlet.
# Source of truth: the Firefly Teams / Exchange Online scanners. Singleton =
# tenant-wide configuration that Firefly records as exactly one asset.
# -----------------------------------------------------------------------------
$TeamsTypes = @(
    # Tenant-wide configurations (one per tenant, Identity "Global")
    @{ Type = 'teams_acs_federation_configuration';    Cmdlet = 'Get-CsTeamsAcsFederationConfiguration';    Singleton = $true }
    @{ Type = 'teams_client_configuration';            Cmdlet = 'Get-CsTeamsClientConfiguration';           Singleton = $true }
    @{ Type = 'teams_external_access_configuration';   Cmdlet = 'Get-CsTenantFederationConfiguration';      Singleton = $true }
    @{ Type = 'teams_guest_calling_configuration';     Cmdlet = 'Get-CsTeamsGuestCallingConfiguration';     Singleton = $true }
    @{ Type = 'teams_guest_meeting_configuration';     Cmdlet = 'Get-CsTeamsGuestMeetingConfiguration';     Singleton = $true }
    @{ Type = 'teams_guest_messaging_configuration';   Cmdlet = 'Get-CsTeamsGuestMessagingConfiguration';   Singleton = $true }
    @{ Type = 'teams_meeting_broadcast_configuration'; Cmdlet = 'Get-CsTeamsMeetingBroadcastConfiguration'; Singleton = $true }
    @{ Type = 'teams_meeting_configuration';           Cmdlet = 'Get-CsTeamsMeetingConfiguration';          Singleton = $true }
    @{ Type = 'teams_messaging_configuration';         Cmdlet = 'Get-CsTeamsMessagingConfiguration';        Singleton = $true }
    @{ Type = 'teams_upgrade_configuration';           Cmdlet = 'Get-CsTeamsUpgradeConfiguration';          Singleton = $true }
    # Policy / rule / route collections (Global + Tag:* + custom)
    @{ Type = 'teams_app_permission_policy';           Cmdlet = 'Get-CsTeamsAppPermissionPolicy' }
    @{ Type = 'teams_app_setup_policy';                Cmdlet = 'Get-CsTeamsAppSetupPolicy' }
    @{ Type = 'teams_calling_line_identity';           Cmdlet = 'Get-CsCallingLineIdentity' }
    @{ Type = 'teams_calling_policy';                  Cmdlet = 'Get-CsTeamsCallingPolicy' }
    @{ Type = 'teams_channels_policy';                 Cmdlet = 'Get-CsTeamsChannelsPolicy' }
    @{ Type = 'teams_emergency_call_routing_policy';   Cmdlet = 'Get-CsTeamsEmergencyCallRoutingPolicy' }
    @{ Type = 'teams_emergency_calling_policy';        Cmdlet = 'Get-CsTeamsEmergencyCallingPolicy' }
    @{ Type = 'teams_ip_phone_policy';                 Cmdlet = 'Get-CsTeamsIPPhonePolicy' }
    @{ Type = 'teams_meeting_broadcast_policy';        Cmdlet = 'Get-CsTeamsMeetingBroadcastPolicy' }
    @{ Type = 'teams_meeting_policy';                  Cmdlet = 'Get-CsTeamsMeetingPolicy' }
    @{ Type = 'teams_messaging_policy';                Cmdlet = 'Get-CsTeamsMessagingPolicy' }
    @{ Type = 'teams_mobility_policy';                 Cmdlet = 'Get-CsTeamsMobilityPolicy' }
    @{ Type = 'teams_online_voice_route';              Cmdlet = 'Get-CsOnlineVoiceRoute' }
    @{ Type = 'teams_online_voice_routing_policy';     Cmdlet = 'Get-CsOnlineVoiceRoutingPolicy' }
    @{ Type = 'teams_template_permission_policy';      Cmdlet = 'Get-CsTeamsTemplatePermissionPolicy' }
    @{ Type = 'teams_tenant_dial_plan';                Cmdlet = 'Get-CsTenantDialPlan' }
    @{ Type = 'teams_translation_rule';                Cmdlet = 'Get-CsTeamsTranslationRule' }
    @{ Type = 'teams_update_management_policy';        Cmdlet = 'Get-CsTeamsUpdateManagementPolicy' }
    # Microsoft-managed built-in policies. Firefly finds them, but the Teams Terraform provider has no
    # resource for this type, so they are not imported into the inventory. Shown, not totalled.
    @{ Type = 'teams_video_interop_service_policy';    Cmdlet = 'Get-CsTeamsVideoInteropServicePolicy'; NotInventoried = $true }
)

$ExchangeTypes = @(
    @{ Type = 'exo_organization_config';                Cmdlet = 'Get-OrganizationConfig'; Singleton = $true }
    @{ Type = 'exo_accepted_domain';                    Cmdlet = 'Get-AcceptedDomain' }
    @{ Type = 'exo_anti_phish_policy';                  Cmdlet = 'Get-AntiPhishPolicy' }
    @{ Type = 'exo_anti_phish_rule';                    Cmdlet = 'Get-AntiPhishRule' }
    @{ Type = 'exo_hosted_content_filter_policy';       Cmdlet = 'Get-HostedContentFilterPolicy' }
    @{ Type = 'exo_hosted_content_filter_rule';         Cmdlet = 'Get-HostedContentFilterRule' }
    @{ Type = 'exo_hosted_outbound_spam_filter_policy'; Cmdlet = 'Get-HostedOutboundSpamFilterPolicy' }
    @{ Type = 'exo_inbound_connector';                  Cmdlet = 'Get-InboundConnector' }
    @{ Type = 'exo_journal_rule';                       Cmdlet = 'Get-JournalRule' }
    @{ Type = 'exo_malware_filter_policy';              Cmdlet = 'Get-MalwareFilterPolicy' }
    @{ Type = 'exo_outbound_connector';                 Cmdlet = 'Get-OutboundConnector' }
    @{ Type = 'exo_remote_domain';                      Cmdlet = 'Get-RemoteDomain' }
    @{ Type = 'exo_retention_policy';                   Cmdlet = 'Get-RetentionPolicy' }
    @{ Type = 'exo_retention_policy_tag';               Cmdlet = 'Get-RetentionPolicyTag' }
    @{ Type = 'exo_role_group';                         Cmdlet = 'Get-RoleGroup' }
    @{ Type = 'exo_safe_attachment_policy';             Cmdlet = 'Get-SafeAttachmentPolicy'; RequiresDefender = $true }
    @{ Type = 'exo_safe_attachment_rule';               Cmdlet = 'Get-SafeAttachmentRule'; RequiresDefender = $true }
    @{ Type = 'exo_safe_links_policy';                  Cmdlet = 'Get-SafeLinksPolicy'; RequiresDefender = $true }
    @{ Type = 'exo_safe_links_rule';                    Cmdlet = 'Get-SafeLinksRule'; RequiresDefender = $true }
    @{ Type = 'exo_transport_rule';                     Cmdlet = 'Get-TransportRule' }
)

# Entra ID: counted through Microsoft Graph v1.0, mirroring Firefly's Entra scanner.
# Cmdlet = the Graph source, shown in the CSV.
$EntraTypes = @(
    @{ Type = 'azuread_user';                                Cmdlet = 'Graph /users' }
    @{ Type = 'azuread_user_license';                        Cmdlet = 'Graph /users licenseAssignmentStates (direct)' }
    @{ Type = 'azuread_group';                               Cmdlet = 'Graph /groups' }
    @{ Type = 'azuread_group_member';                        Cmdlet = 'Graph /groups/{id}/members' }
    @{ Type = 'azuread_group_license';                       Cmdlet = 'Graph /groups assignedLicenses' }
    @{ Type = 'azuread_application';                         Cmdlet = 'Graph /applications' }
    @{ Type = 'azuread_application_registration';            Cmdlet = 'Graph /applications' }
    @{ Type = 'azuread_application_owner';                   Cmdlet = 'Graph /applications/{id}/owners' }
    @{ Type = 'azuread_application_password';                Cmdlet = 'Graph /applications passwordCredentials' }
    @{ Type = 'azuread_application_certificate';             Cmdlet = 'Graph /applications keyCredentials' }
    @{ Type = 'azuread_application_federated_identity_credential'; Cmdlet = 'Graph /applications/{id}/federatedIdentityCredentials' }
    @{ Type = 'azuread_service_principal';                   Cmdlet = 'Graph /servicePrincipals' }
    @{ Type = 'azuread_service_principal_password';          Cmdlet = 'Graph /servicePrincipals passwordCredentials' }
    @{ Type = 'azuread_service_principal_certificate';       Cmdlet = 'Graph /servicePrincipals keyCredentials' }
    @{ Type = 'azuread_app_role_assignment';                 Cmdlet = 'Graph /servicePrincipals/{id}/appRoleAssignedTo' }
    @{ Type = 'azuread_service_principal_claims_mapping_policy_assignment'; Cmdlet = 'Graph /servicePrincipals/{id}/claimsMappingPolicies' }
    @{ Type = 'azuread_service_principal_delegated_permission_grant'; Cmdlet = 'Graph /oauth2PermissionGrants' }
    @{ Type = 'azuread_directory_role';                      Cmdlet = 'Graph /directoryRoles' }
    @{ Type = 'azuread_directory_role_member';               Cmdlet = 'Graph /directoryRoles/{id}/members' }
    @{ Type = 'azuread_directory_role_assignment';           Cmdlet = 'Graph /roleManagement/directory/roleAssignments' }
    @{ Type = 'azuread_custom_directory_role';               Cmdlet = 'Graph /roleManagement/directory/roleDefinitions (custom)' }
    @{ Type = 'azuread_directory_role_eligibility_schedule_request'; Cmdlet = 'Graph /roleManagement/directory/roleEligibilityScheduleRequests' }
    @{ Type = 'azuread_administrative_unit';                 Cmdlet = 'Graph /directory/administrativeUnits' }
    @{ Type = 'azuread_administrative_unit_member';          Cmdlet = 'Graph /directory/administrativeUnits/{id}/members' }
    @{ Type = 'azuread_administrative_unit_role_member';     Cmdlet = 'Graph /directory/administrativeUnits/{id}/scopedRoleMembers' }
    @{ Type = 'azuread_conditional_access_policy';           Cmdlet = 'Graph /identity/conditionalAccess/policies' }
    @{ Type = 'azuread_named_location';                      Cmdlet = 'Graph /identity/conditionalAccess/namedLocations' }
    @{ Type = 'azuread_authentication_strength_policy';      Cmdlet = 'Graph /policies/authenticationStrengthPolicies' }
    @{ Type = 'azuread_claims_mapping_policy';               Cmdlet = 'Graph /policies/claimsMappingPolicies' }
    @{ Type = 'azuread_privileged_access_group_assignment_schedule';  Cmdlet = 'Graph PIM group assignmentSchedules (per group)' }
    @{ Type = 'azuread_privileged_access_group_eligibility_schedule'; Cmdlet = 'Graph PIM group eligibilitySchedules (per group)' }
    @{ Type = 'azuread_group_role_management_policy';        Cmdlet = 'Graph /policies/roleManagementPolicies (per group)' }
    @{ Type = 'azuread_access_package';                      Cmdlet = 'Graph entitlementManagement/accessPackages' }
    @{ Type = 'azuread_access_package_catalog';              Cmdlet = 'Graph entitlementManagement/catalogs' }
    @{ Type = 'azuread_access_package_assignment_policy';    Cmdlet = 'Graph entitlementManagement/assignmentPolicies' }
    @{ Type = 'azuread_access_package_catalog_role_assignment'; Cmdlet = 'Graph /roleManagement/entitlementManagement/roleAssignments' }
    @{ Type = 'azuread_access_package_resource_catalog_association'; Cmdlet = 'Graph entitlementManagement/catalogs/{id}/resources' }
    @{ Type = 'azuread_access_package_resource_package_association'; Cmdlet = 'Graph entitlementManagement/accessPackages/{id}/resourceRoleScopes' }
    @{ Type = 'azuread_client_config';                       Cmdlet = 'Graph (tenant singleton)' }
    @{ Type = 'azuread_domains';                             Cmdlet = 'Graph /domains (tenant singleton)' }
)

# Delegated (interactive) Graph scopes, all read-only.
$EntraScopes = @(
    'Directory.Read.All', 'Policy.Read.All', 'RoleManagement.Read.Directory', 'EntitlementManagement.Read.All',
    'PrivilegedAccess.Read.AzureADGroup', 'RoleManagementPolicy.Read.AzureADGroup'
)

$ServiceInfo = @{
    Teams    = @{ Label = 'Microsoft Teams'; Module = 'MicrosoftTeams';           Types = $TeamsTypes }
    Exchange = @{ Label = 'Exchange Online'; Module = 'ExchangeOnlineManagement'; Types = $ExchangeTypes }
    Entra    = @{ Label = 'Entra ID';        Module = 'Microsoft.Graph.Authentication'; Types = $EntraTypes }
}

$AppOnly = [bool]($ClientId -and ($CertificateThumbprint -or $ClientSecret))
if ($ClientId -and -not $AppOnly) {
    throw 'App-only sign-in needs -ClientId plus -CertificateThumbprint or -ClientSecret (or M365_CLIENT_SECRET).'
}
if ($AppOnly -and -not $TenantId) {
    throw 'App-only sign-in needs -TenantId (or M365_TENANT_ID).'
}

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------
function Write-Line([string] $Char = '-') { Write-Host ($Char * 68) }

$OnWindows = if ($PSVersionTable.PSVersion.Major -lt 6) { $true } else { [bool]$IsWindows }

# Parent process: make sure the module is installed, without loading it.
function Assert-ModuleInstalled([string] $Name) {
    if (Get-Module -ListAvailable -Name $Name) { return }
    if ($NoInstall) { throw "Module '$Name' is not installed. Run: Install-Module $Name -Scope CurrentUser" }
    $answer = Read-Host "Module '$Name' is not installed. Install it now for the current user from the PowerShell Gallery? [y/N]"
    if ($answer -notmatch '^(y|yes)$') { throw "Module '$Name' is required. Run: Install-Module $Name -Scope CurrentUser" }
    Install-Module -Name $Name -Scope CurrentUser -Force -AllowClobber -ErrorAction Stop
}

# Worker process: load the module.
function Use-RequiredModule([string] $Name) {
    Import-Module $Name -ErrorAction Stop -WarningAction SilentlyContinue | Out-Null
}

function Get-AppToken([string] $Scope) {
    $body = @{
        client_id     = $ClientId
        client_secret = $ClientSecret
        scope         = $Scope
        grant_type    = 'client_credentials'
    }
    $uri = "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/token"
    (Invoke-RestMethod -Method Post -Uri $uri -Body $body -ContentType 'application/x-www-form-urlencoded').access_token
}

function Resolve-InitialDomain {
    if ($Organization) { return $Organization }
    if ($ClientSecret) {
        try {
            $graph = Get-AppToken 'https://graph.microsoft.com/.default'
            $org = Invoke-RestMethod -Uri 'https://graph.microsoft.com/v1.0/organization?$select=verifiedDomains' `
                -Headers @{ Authorization = "Bearer $graph" }
            $initial = $org.value[0].verifiedDomains | Where-Object { $_.isInitial } | Select-Object -First 1
            if ($initial) { return $initial.name }
        } catch { Write-Verbose "Could not read /organization from Graph: $($_.Exception.Message)" }
    }
    throw 'Exchange Online app-only sign-in needs -Organization <tenant>.onmicrosoft.com.'
}

function Connect-Teams {
    Use-RequiredModule 'MicrosoftTeams'
    if ($AppOnly -and $CertificateThumbprint) {
        Connect-MicrosoftTeams -TenantId $TenantId -ApplicationId $ClientId -CertificateThumbprint $CertificateThumbprint | Out-Null
    } elseif ($AppOnly) {
        $graph = Get-AppToken 'https://graph.microsoft.com/.default'
        $teams = Get-AppToken '48ac35b8-9aa8-4d74-927d-1f4a14a0b239/.default'   # Skype and Teams Tenant Admin API
        Connect-MicrosoftTeams -AccessTokens @($graph, $teams) | Out-Null
    } else {
        $p = @{}
        if ($TenantId)   { $p.TenantId = $TenantId }
        # The module's browser sign-in calls a Windows-only API, so macOS/Linux use a device code.
        if ($DeviceCode -or -not $OnWindows) { $p.UseDeviceAuthentication = $true }
        Connect-MicrosoftTeams @p | Out-Null
    }
}

function Connect-Exchange {
    Use-RequiredModule 'ExchangeOnlineManagement'
    $p = @{ ShowBanner = $false }
    if ($AppOnly -and $CertificateThumbprint) {
        $p.AppId = $ClientId; $p.CertificateThumbprint = $CertificateThumbprint; $p.Organization = Resolve-InitialDomain
    } elseif ($AppOnly) {
        $p.AccessToken = Get-AppToken 'https://outlook.office365.com/.default'; $p.Organization = Resolve-InitialDomain
    } elseif ($DeviceCode) {
        $p.Device = $true
    }
    Connect-ExchangeOnline @p | Out-Null
}

function Connect-Entra {
    Use-RequiredModule 'Microsoft.Graph.Authentication'
    # Process scope: the token is not cached to disk.
    $p = @{ NoWelcome = $true; ContextScope = 'Process'; ErrorAction = 'Stop' }
    if ($AppOnly -and $CertificateThumbprint) {
        $p.TenantId = $TenantId; $p.ClientId = $ClientId; $p.CertificateThumbprint = $CertificateThumbprint
    } elseif ($AppOnly) {
        $secure = ConvertTo-SecureString $ClientSecret -AsPlainText -Force
        $p.TenantId = $TenantId
        $p.ClientSecretCredential = New-Object System.Management.Automation.PSCredential($ClientId, $secure)
    } else {
        $p.Scopes = $EntraScopes
        if ($TenantId)   { $p.TenantId = $TenantId }
        if ($DeviceCode) { $p.UseDeviceCode = $true }
    }
    Connect-MgGraph @p | Out-Null
}

# --- Microsoft Graph helpers (Entra) ------------------------------------------
$GraphBase  = 'https://graph.microsoft.com/v1.0'
$EntraCache = @{}

function Invoke-Graph([string] $Method, [string] $Uri, $Body) {
    # Invoke-MgGraphRequest retries throttled (429/503) calls itself.
    $p = @{ Method = $Method; Uri = $Uri; OutputType = 'HashTable'; ErrorAction = 'Stop' }
    if ($null -ne $Body) { $p.Body = ($Body | ConvertTo-Json -Depth 8 -Compress); $p.ContentType = 'application/json' }
    Invoke-MgGraphRequest @p
}

function Test-LicenseError([string] $Text) { return ($Text -match 'AadPremiumLicenseRequired') }

# GET a collection and follow @odata.nextLink. Returns the items (wrap the call in @()).
function Get-GraphAll([string] $PathOrUrl, [switch] $LicenseOptional) {
    $uri = if ($PathOrUrl -like 'https://*') { $PathOrUrl } else { $GraphBase + $PathOrUrl }
    $items = New-Object System.Collections.Generic.List[object]
    while ($uri) {
        try {
            $page = Invoke-Graph 'GET' $uri $null
        } catch {
            $detail = "$(if ($_.ErrorDetails) { $_.ErrorDetails.Message }) $($_.Exception.Message)"
            if ($LicenseOptional -and (Test-LicenseError $detail)) { return @() }   # feature not licensed: nothing to count
            throw
        }
        foreach ($v in @($page['value'])) { if ($null -ne $v) { $items.Add($v) } }
        $uri = $page['@odata.nextLink']
    }
    return $items.ToArray()
}

# GET many child collections through JSON batching (20 per call), following
# nextLink per child. 404 (parent deleted meanwhile) and "not licensed" count as
# empty; anything else (403 included) fails the type, as it does in Firefly.
function Get-GraphChildren([string[]] $Paths) {
    $result = @{}
    for ($i = 0; $i -lt $Paths.Count; $i += 20) {
        $chunk = @($Paths[$i..([Math]::Min($i + 19, $Paths.Count - 1))])
        $requests = @(for ($j = 0; $j -lt $chunk.Count; $j++) { @{ id = "$j"; method = 'GET'; url = $chunk[$j] } })
        $resp = Invoke-Graph 'POST' ($GraphBase + '/$batch') @{ requests = $requests }
        foreach ($r in @($resp['responses'])) {
            $path   = $chunk[[int]$r['id']]
            $status = [int]$r['status']
            if ($status -eq 200) {
                $vals = New-Object System.Collections.Generic.List[object]
                foreach ($v in @($r['body']['value'])) { if ($null -ne $v) { $vals.Add($v) } }
                $next = $r['body']['@odata.nextLink']
                if ($next) { foreach ($v in @(Get-GraphAll $next)) { $vals.Add($v) } }
                $result[$path] = $vals.ToArray()
            } elseif ($status -eq 404) {
                $result[$path] = @()
            } elseif ($status -eq 429 -or $status -ge 500) {
                $result[$path] = @(Get-GraphAll $path -LicenseOptional)    # retried with backoff by the SDK
            } else {
                $text = ($r['body'] | ConvertTo-Json -Depth 6 -Compress)
                if (Test-LicenseError $text) { $result[$path] = @() }
                else { throw "Graph GET $path returned $status`: $text" }
            }
        }
    }
    return $result
}

function Get-EntraCached([string] $Key, [string] $Path) {
    if (-not $EntraCache.ContainsKey($Key)) { $EntraCache[$Key] = @(Get-GraphAll $Path) }
    return $EntraCache[$Key]
}
function Get-EntraUsers  { Get-EntraCached 'users'  '/users?$select=id,licenseAssignmentStates&$top=999' }
function Get-EntraGroups { Get-EntraCached 'groups' '/groups?$select=id,assignedLicenses&$top=999' }
function Get-EntraApps   { Get-EntraCached 'apps'   '/applications?$select=id,passwordCredentials,keyCredentials&$top=999' }
function Get-EntraSps    { Get-EntraCached 'sps'    '/servicePrincipals?$select=id,passwordCredentials,keyCredentials&$top=999' }
function Get-EntraRoles  { Get-EntraCached 'roles'  '/directoryRoles?$select=id' }
function Get-EntraAUs    { Get-EntraCached 'aus'    '/directory/administrativeUnits?$select=id' }

function Get-Ids($objects, [string] $Field = 'id') {
    foreach ($o in @($objects)) { if ($o -and $o[$Field]) { "$($o[$Field])" } }
}

# For each parent, list a child collection; returns "<identity>" strings built by $MakeId.
function Get-EntraChildIds($parents, [string] $PathFormat, [scriptblock] $MakeId) {
    $parentIds = @(Get-Ids $parents)
    if ($parentIds.Count -eq 0) { return @() }
    $paths = @($parentIds | ForEach-Object { $PathFormat -f $_ })
    $children = Get-GraphChildren $paths
    foreach ($pid_ in $parentIds) {
        foreach ($c in @($children[($PathFormat -f $pid_)])) {
            if ($c) { $id = & $MakeId $pid_ $c; if ($id) { $id } }
        }
    }
}

function Get-EntraTypeItems([string] $Type) {
    $em = '/identityGovernance/entitlementManagement'
    switch ($Type) {
        'azuread_user'      { return @(Get-Ids (Get-EntraUsers)) }
        'azuread_user_license' {
            return @(foreach ($u in @(Get-EntraUsers)) {
                foreach ($st in @($u['licenseAssignmentStates'])) {
                    if ($st -and -not $st['assignedByGroup'] -and $st['skuId']) { "$($u['id'])/license/$($st['skuId'])" }
                }
            })
        }
        'azuread_group'     { return @(Get-Ids (Get-EntraGroups)) }
        'azuread_group_member' {
            return @(Get-EntraChildIds (Get-EntraGroups) '/groups/{0}/members?$select=id&$top=999' { param($g, $c) "$g/member/$($c['id'])" })
        }
        'azuread_group_license' {
            return @(foreach ($g in @(Get-EntraGroups)) {
                foreach ($l in @($g['assignedLicenses'])) { if ($l -and $l['skuId']) { "$($g['id'])/license/$($l['skuId'])" } }
            })
        }
        { $_ -in 'azuread_application', 'azuread_application_registration' } { return @(Get-Ids (Get-EntraApps)) }
        'azuread_application_owner' {
            return @(Get-EntraChildIds (Get-EntraApps) '/applications/{0}/owners?$select=id&$top=999' { param($a, $c) "/applications/$a/owners/$($c['id'])" })
        }
        'azuread_application_password'    { return @(foreach ($a in @(Get-EntraApps)) { Get-Ids $a['passwordCredentials'] 'keyId' }) }
        'azuread_application_certificate' { return @(foreach ($a in @(Get-EntraApps)) { Get-Ids $a['keyCredentials'] 'keyId' }) }
        'azuread_application_federated_identity_credential' {
            return @(Get-EntraChildIds (Get-EntraApps) '/applications/{0}/federatedIdentityCredentials?$select=id' { param($a, $c) "$($c['id'])" })
        }
        'azuread_service_principal'             { return @(Get-Ids (Get-EntraSps)) }
        'azuread_service_principal_password'    { return @(foreach ($sp in @(Get-EntraSps)) { Get-Ids $sp['passwordCredentials'] 'keyId' }) }
        'azuread_service_principal_certificate' { return @(foreach ($sp in @(Get-EntraSps)) { Get-Ids $sp['keyCredentials'] 'keyId' }) }
        'azuread_app_role_assignment' {
            return @(Get-EntraChildIds (Get-EntraSps) '/servicePrincipals/{0}/appRoleAssignedTo?$select=id' { param($s, $c) "$($c['id'])" })
        }
        'azuread_service_principal_claims_mapping_policy_assignment' {
            return @(Get-EntraChildIds (Get-EntraSps) '/servicePrincipals/{0}/claimsMappingPolicies?$select=id' { param($s, $c) "/servicePrincipals/$s/claimsMappingPolicies/$($c['id'])" })
        }
        'azuread_service_principal_delegated_permission_grant' { return @(Get-Ids (Get-GraphAll '/oauth2PermissionGrants?$select=id')) }
        'azuread_directory_role' { return @(Get-Ids (Get-EntraRoles)) }
        'azuread_directory_role_member' {   # this endpoint rejects $top
            return @(Get-EntraChildIds (Get-EntraRoles) '/directoryRoles/{0}/members?$select=id' { param($r, $c) "/directoryRoles/$r/members/$($c['id'])" })
        }
        'azuread_directory_role_assignment' { return @(Get-Ids (Get-GraphAll '/roleManagement/directory/roleAssignments?$select=id')) }
        'azuread_custom_directory_role' {
            return @(Get-Ids (Get-GraphAll '/roleManagement/directory/roleDefinitions?$filter=isBuiltIn%20eq%20false&$select=id'))
        }
        'azuread_directory_role_eligibility_schedule_request' {
            return @(Get-Ids (Get-GraphAll '/roleManagement/directory/roleEligibilityScheduleRequests?$select=id' -LicenseOptional))
        }
        'azuread_administrative_unit' { return @(Get-Ids (Get-EntraAUs)) }
        'azuread_administrative_unit_member' {
            return @(Get-EntraChildIds (Get-EntraAUs) '/directory/administrativeUnits/{0}/members?$select=id' { param($u, $c) "/directory/administrativeUnits/$u/members/$($c['id'])" })
        }
        'azuread_administrative_unit_role_member' {
            return @(Get-EntraChildIds (Get-EntraAUs) '/directory/administrativeUnits/{0}/scopedRoleMembers' { param($u, $c) "/directory/administrativeUnits/$u/scopedRoleMembers/$($c['id'])" })
        }
        'azuread_conditional_access_policy' { return @(Get-Ids (Get-GraphAll '/identity/conditionalAccess/policies?$select=id' -LicenseOptional)) }
        'azuread_named_location'            { return @(Get-Ids (Get-GraphAll '/identity/conditionalAccess/namedLocations?$select=id' -LicenseOptional)) }
        'azuread_authentication_strength_policy' { return @(Get-Ids (Get-GraphAll '/policies/authenticationStrengthPolicies?$select=id' -LicenseOptional)) }
        'azuread_claims_mapping_policy'     { return @(Get-Ids (Get-GraphAll '/policies/claimsMappingPolicies?$select=id' -LicenseOptional)) }
        'azuread_privileged_access_group_assignment_schedule' {
            return @(Get-EntraChildIds (Get-EntraGroups) '/identityGovernance/privilegedAccess/group/assignmentSchedules?$filter=groupId%20eq%20%27{0}%27&$select=id' { param($g, $c) "$($c['id'])" })
        }
        'azuread_privileged_access_group_eligibility_schedule' {
            return @(Get-EntraChildIds (Get-EntraGroups) '/identityGovernance/privilegedAccess/group/eligibilitySchedules?$filter=groupId%20eq%20%27{0}%27&$select=id' { param($g, $c) "$($c['id'])" })
        }
        'azuread_group_role_management_policy' {
            return @(Get-EntraChildIds (Get-EntraGroups) '/policies/roleManagementPolicies?$filter=scopeId%20eq%20%27{0}%27%20and%20scopeType%20eq%20%27Group%27&$select=id' { param($g, $c) "$($c['id'])" })
        }
        'azuread_access_package'                   { return @(Get-Ids (Get-GraphAll ($em + '/accessPackages?$select=id') -LicenseOptional)) }
        'azuread_access_package_catalog'           { return @(Get-Ids (Get-GraphAll ($em + '/catalogs?$select=id') -LicenseOptional)) }
        'azuread_access_package_assignment_policy' { return @(Get-Ids (Get-GraphAll ($em + '/assignmentPolicies?$select=id') -LicenseOptional)) }
        'azuread_access_package_catalog_role_assignment' {
            return @(foreach ($ra in @(Get-GraphAll '/roleManagement/entitlementManagement/roleAssignments?$select=id,appScopeId' -LicenseOptional)) {
                $scope = "$($ra['appScopeId'])"
                if ($scope.StartsWith('/AccessPackageCatalog/') -and $scope.Length -gt 22 -and $ra['id']) { "$($ra['id'])" }
            })
        }
        'azuread_access_package_resource_catalog_association' {
            $catalogs = @(Get-GraphAll ($em + '/catalogs?$select=id') -LicenseOptional)
            return @(Get-EntraChildIds $catalogs ($em + '/catalogs/{0}/resources?$select=id,originId') { param($cat, $c) if ($c['originId']) { "$cat/$($c['originId'])" } })
        }
        'azuread_access_package_resource_package_association' {
            $packages = @(Get-GraphAll ($em + '/accessPackages?$select=id') -LicenseOptional)
            return @(Get-EntraChildIds $packages ($em + '/accessPackages/{0}/resourceRoleScopes?$expand=role,scope') {
                param($ap, $c)
                $origin = if ($c['scope']) { $c['scope']['originId'] } else { $null }
                $access = if ($c['role'])  { $c['role']['displayName'] } else { $null }
                if ($c['id'] -and $origin -and $access) { "$ap/$($c['id'])/$origin/$access" }
            })
        }
        'azuread_client_config' {
            $ctx = Get-MgContext
            return @("$($ctx.ClientId)")
        }
        'azuread_domains' {
            $null = Get-GraphAll '/domains?$select=id'   # fails here if the account cannot read the directory
            return @("$((Get-MgContext).TenantId)")
        }
        default { throw "unknown Entra type $Type" }
    }
}

function Get-IdentityString($obj) {
    foreach ($field in 'Identity', 'Name', 'Id') {
        $prop = $obj.PSObject.Properties[$field]
        if ($prop -and $null -ne $prop.Value -and "$($prop.Value)" -ne '') { return "$($prop.Value)" }
    }
    return ''
}

# Runs the read cmdlet for one type. Returns the identities counted.
function Get-TypeItems($spec) {
    $cmd = Get-Command -Name $spec.Cmdlet -ErrorAction SilentlyContinue
    if (-not $cmd) {
        throw "cmdlet not available in this session (missing admin role or license, or an outdated module: Update-Module $($ServiceInfo[$spec.Service].Module))"
    }
    $p = @{ ErrorAction = 'Stop'; WarningAction = 'SilentlyContinue' }
    $isSingleton = $spec.ContainsKey('Singleton') -and $spec.Singleton
    if ($isSingleton -and $cmd.Parameters.ContainsKey('Identity') -and $spec.Type -like 'teams_*') { $p.Identity = 'Global' }
    if ($cmd.Parameters.ContainsKey('ResultSize')) { $p.ResultSize = 'Unlimited' }   # default caps at 1000

    $objects = @(& $spec.Cmdlet @p)

    $ids = New-Object System.Collections.Generic.List[string]
    if ($isSingleton) {
        if ($objects.Count -gt 0) {
            $id = Get-IdentityString $objects[0]
            if (-not $id) { $id = 'Global' }
            $ids.Add($id)
        }
    } else {
        foreach ($o in $objects) {
            $id = Get-IdentityString $o
            if ($id) { $ids.Add($id) }
        }
    }
    return $ids.ToArray()   # callers wrap in @() so 0 / 1 / many items all come back as an array
}

# -----------------------------------------------------------------------------
# Worker: count one service, write the result as JSON for the parent, exit.
# -----------------------------------------------------------------------------
if ($WorkerOutput) {
    $svc  = $Services[0]
    $info = $ServiceInfo[$svc]
    $out  = [ordered]@{ Service = $svc; Tenant = $TenantId; ConnectError = $null; Results = @(); Items = @(); Failed = @(); Notes = @() }
    Write-Host "Connecting to $($info.Label)..."
    try {
        switch ($svc) { 'Teams' { Connect-Teams } 'Exchange' { Connect-Exchange } 'Entra' { Connect-Entra } }
    } catch {
        $out.ConnectError = ($_.Exception.Message -split "`n")[0]
        $out | ConvertTo-Json -Depth 5 | Set-Content -Path $WorkerOutput -Encoding UTF8
        exit 0
    }
    if (-not $out.Tenant) {
        try {
            switch ($svc) {
                'Teams'    { $out.Tenant = "$((Get-CsTenant -ErrorAction Stop).TenantId)" }
                'Exchange' { $out.Tenant = "$((Get-ConnectionInformation | Select-Object -First 1).TenantID)" }
                'Entra'    { $out.Tenant = "$((Get-MgContext).TenantId)" }
            }
        } catch { Write-Verbose "Could not read the tenant ID: $($_.Exception.Message)" }
    }

    Write-Host "Counting $($info.Label) objects ($($info.Types.Count) types)..."
    $results = New-Object System.Collections.Generic.List[object]
    $items   = New-Object System.Collections.Generic.List[object]
    $failed  = New-Object System.Collections.Generic.List[string]
    $notes   = New-Object System.Collections.Generic.List[string]
    foreach ($spec in $info.Types) {
        $spec.Service = $svc
        $count = $null
        $needsDefender = $spec.ContainsKey('RequiresDefender') -and $spec.RequiresDefender
        if ($needsDefender -and -not (Get-Command -Name $spec.Cmdlet -ErrorAction SilentlyContinue)) {
            # Exchange only exposes these cmdlets when the tenant has Defender for Office 365.
            $notes.Add($spec.Type)
            $results.Add([ordered]@{ TerraformType = $spec.Type; Cmdlet = $spec.Cmdlet; Count = 0; NotInventoried = $false })
            continue
        }
        try {
            if ($svc -eq 'Entra') { $ids = @(Get-EntraTypeItems $spec.Type) } else { $ids = @(Get-TypeItems $spec) }
            $count = $ids.Count
            foreach ($id in $ids) { $items.Add([ordered]@{ TerraformType = $spec.Type; Identity = $id }) }
        } catch {
            $failed.Add(('{0} ({1}): {2}' -f $spec.Type, $spec.Cmdlet, ($_.Exception.Message -split "`n")[0]))
        }
        $notInv = $spec.ContainsKey('NotInventoried') -and $spec.NotInventoried
        $results.Add([ordered]@{ TerraformType = $spec.Type; Cmdlet = $spec.Cmdlet; Count = $count; NotInventoried = $notInv })
    }
    $out.Results = $results.ToArray(); $out.Items = $items.ToArray(); $out.Failed = $failed.ToArray(); $out.Notes = $notes.ToArray()
    try {
        switch ($svc) {
            'Teams'    { Disconnect-MicrosoftTeams -ErrorAction SilentlyContinue | Out-Null }
            'Exchange' { Disconnect-ExchangeOnline -Confirm:$false -ErrorAction SilentlyContinue | Out-Null }
            'Entra'    { Disconnect-MgGraph -ErrorAction SilentlyContinue | Out-Null }
        }
    } catch { }
    $out | ConvertTo-Json -Depth 5 | Set-Content -Path $WorkerOutput -Encoding UTF8
    exit 0
}

# -----------------------------------------------------------------------------
# Main: run one worker process per service, then report.
# -----------------------------------------------------------------------------
$stamp   = Get-Date -Format 'yyyyMMdd_HHmmss'
$results = New-Object System.Collections.Generic.List[object]
$items   = New-Object System.Collections.Generic.List[object]
$failed  = New-Object System.Collections.Generic.List[string]
$skippedServices = New-Object System.Collections.Generic.List[string]
$tenants = New-Object System.Collections.Generic.List[string]
$defenderMissing = New-Object System.Collections.Generic.List[string]

Write-Line '='
Write-Host ' Firefly - Microsoft 365 Supported Asset Count'
Write-Host (' Version:  {0} (PowerShell {1})' -f $ScriptVersion, $PSVersionTable.PSVersion)
Write-Host (' Services: {0}' -f (($Services | ForEach-Object { $ServiceInfo[$_].Label }) -join ', '))
Write-Host (' Sign-in:  {0}' -f $(if ($AppOnly) { "app-only ($ClientId)" } else { 'interactive admin' }))
Write-Host (' Date:     {0}' -f (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd HH:mm \U\T\C'))
Write-Line '='

$exe = (Get-Process -Id $PID).Path
if ($ClientSecret) { $env:M365_CLIENT_SECRET = $ClientSecret }   # hand the secret to the worker via env, not argv
foreach ($svc in $Services) {
    $info = $ServiceInfo[$svc]
    try { Assert-ModuleInstalled $info.Module } catch {
        Write-Warning $_.Exception.Message
        $skippedServices.Add($info.Label)
        continue
    }
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("firefly_m365_{0}_{1}.json" -f $svc, [guid]::NewGuid().ToString('N'))
    $childArgs = @('-NoProfile', '-File', $PSCommandPath, '-Services', $svc, '-WorkerOutput', $tmp)
    if ($TenantId)              { $childArgs += @('-TenantId', $TenantId) }
    if ($ClientId)              { $childArgs += @('-ClientId', $ClientId) }
    if ($CertificateThumbprint) { $childArgs += @('-CertificateThumbprint', $CertificateThumbprint) }
    if ($Organization)          { $childArgs += @('-Organization', $Organization) }
    if ($DeviceCode)            { $childArgs += '-DeviceCode' }
    if ($VerbosePreference -eq 'Continue') { $childArgs += '-Verbose' }
    & $exe @childArgs

    $data = $null
    if (Test-Path $tmp) {
        $data = Get-Content -Path $tmp -Raw | ConvertFrom-Json
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    }
    if (-not $data) {
        Write-Warning "The $($info.Label) worker exited without a result."
        $skippedServices.Add($info.Label)
        continue
    }
    if ($data.ConnectError) {
        Write-Warning "Could not sign in to $($info.Label): $($data.ConnectError)"
        $skippedServices.Add($info.Label)
        continue
    }
    if ($data.Tenant -and -not $tenants.Contains("$($data.Tenant)")) { $tenants.Add("$($data.Tenant)") }
    foreach ($r in @($data.Results)) {
        $results.Add([pscustomobject]@{ Service = $info.Label; TerraformType = $r.TerraformType; Cmdlet = $r.Cmdlet; Count = $r.Count; NotInventoried = [bool]$r.NotInventoried })
    }
    foreach ($i in @($data.Items)) {
        $items.Add([pscustomobject]@{ Service = $info.Label; TerraformType = $i.TerraformType; Identity = $i.Identity })
    }
    foreach ($f in @($data.Failed)) { $failed.Add("$f") }
    foreach ($n in @($data.Notes))  { $defenderMissing.Add("$n") }
}

# --- Report ------------------------------------------------------------------
Write-Host ''
if ($tenants.Count -gt 0) { Write-Host ("Tenant: {0}" -f ($tenants -join ', ')) }
if ($tenants.Count -gt 1) { Write-Warning 'Teams and Exchange were read from different tenants: check the accounts you signed in with.' }
Write-Line
Write-Host ('{0,-56} {1,10}' -f 'Firefly-supported Terraform type', 'Count')
Write-Line
$total = 0
foreach ($svc in $Services) {
    $label = $ServiceInfo[$svc].Label
    $rows = @($results | Where-Object { $_.Service -eq $label -and -not $_.NotInventoried } | Sort-Object TerraformType)
    if ($rows.Count -eq 0) { continue }
    $sub = 0
    foreach ($r in $rows) {
        $shown = if ($null -eq $r.Count) { 'ERROR' } else { $r.Count }
        Write-Host ('{0,-56} {1,10}' -f $r.TerraformType, $shown)
        if ($null -ne $r.Count) { $sub += [int]$r.Count }
    }
    Write-Host ('{0,-56} {1,10}' -f "  $label subtotal", $sub)
    Write-Line
    $total += $sub
}
Write-Host ('{0,-56} {1,10}' -f 'TOTAL Firefly-supported Microsoft 365 assets', $total)
Write-Line

$notInvRows = @($results | Where-Object { $_.NotInventoried } | Sort-Object TerraformType)
if ($notInvRows.Count -gt 0) {
    Write-Host ''
    Write-Host 'Found but not in the total (Microsoft built-ins that Firefly does not import into its inventory today):'
    foreach ($r in $notInvRows) {
        $shown = if ($null -eq $r.Count) { 'ERROR' } else { $r.Count }
        Write-Host ('  {0,-54} {1,10}' -f $r.TerraformType, $shown)
    }
}

if ($ShowItems -and $items.Count -gt 0) {
    Write-Host ''
    Write-Host 'Objects counted:'
    $items | Sort-Object TerraformType, Identity | ForEach-Object {
        Write-Host ('  {0,-44} {1}' -f $_.TerraformType, $_.Identity)
    }
}

if ($defenderMissing.Count -gt 0) {
    Write-Host ''
    Write-Host ('Counted as 0: {0}' -f ($defenderMissing -join ', '))
    Write-Host '  These Exchange cmdlets are only available with Microsoft Defender for Office 365 (and the'
    Write-Host '  Security Reader role). If the tenant has Defender, re-run with an account that has that role.'
}
if ($skippedServices.Count -gt 0) {
    Write-Host ''
    Write-Warning ('Not counted (module missing or sign-in failed, see above): {0}' -f ($skippedServices -join ', '))
}
if ($failed.Count -gt 0) {
    Write-Host ''
    Write-Warning 'These types could not be read and are NOT in the total (usually a missing admin role or license):'
    foreach ($f in $failed) { Write-Host "  - $f" }
}

# --- CSV ---------------------------------------------------------------------
if (-not (Test-Path $OutDir)) { New-Item -ItemType Directory -Path $OutDir | Out-Null }
$csv = Join-Path $OutDir "firefly_m365_asset_count_$stamp.csv"
$rowsOut = @($results | Sort-Object Service, TerraformType | Select-Object Service, TerraformType, @{ n = 'Source'; e = { $_.Cmdlet } },
    @{ n = 'Count'; e = { if ($null -eq $_.Count) { 'ERROR' } else { $_.Count } } },
    @{ n = 'InTotal'; e = { -not $_.NotInventoried } }, @{ n = 'ToolVersion'; e = { $ScriptVersion } })
$rowsOut += [pscustomobject]@{ Service = 'TOTAL'; TerraformType = ''; Source = ''; Count = $total; InTotal = ''; ToolVersion = $ScriptVersion }
$csvArgs = @{ Encoding = 'UTF8' }
if ($PSVersionTable.PSVersion.Major -lt 6) { $csvArgs.NoTypeInformation = $true }   # 5.1 adds a #TYPE line otherwise
$rowsOut | Export-Csv -Path $csv @csvArgs
Write-Host ''
Write-Host "CSV written to: $csv"
if ($ShowItems) {
    $itemsCsv = Join-Path $OutDir "firefly_m365_asset_items_$stamp.csv"
    $items | Sort-Object Service, TerraformType, Identity | Export-Csv -Path $itemsCsv @csvArgs
    Write-Host "Items CSV written to: $itemsCsv"
}

if ($failed.Count -gt 0 -or $skippedServices.Count -gt 0) { exit 2 }
exit 0
