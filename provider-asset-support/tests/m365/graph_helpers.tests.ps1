# Unit test for the Microsoft Graph helpers in firefly_m365_asset_count.ps1
# (paging inside JSON batches, deleted parents, unlicensed features, 403s).
# Runs offline against a fake Invoke-MgGraphRequest; no sign-in needed.
#   pwsh -NoProfile -File tests/m365/graph_helpers.tests.ps1 -ScriptPath scripts/firefly_m365_asset_count.ps1
param([string] $ScriptPath)
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
# Load only the Graph helper functions from the script (not its main body).
$ast = [System.Management.Automation.Language.Parser]::ParseFile($ScriptPath, [ref]$null, [ref]$null)
$names = 'Invoke-Graph', 'Test-LicenseError', 'Get-GraphAll', 'Get-GraphChildren'
$ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $names -contains $n.Name }, $true) |
    ForEach-Object { . ([scriptblock]::Create($_.Extent.Text)) }
$GraphBase = 'https://graph.microsoft.com/v1.0'

# Fake Graph: /groups/g1/members has 2 pages; g2 deleted (404); g3 unlicensed (400 AadPremiumLicenseRequired); 25 parents total.
function Invoke-MgGraphRequest {
    param($Method, $Uri, $OutputType, $Body, $ContentType, $ErrorAction)
    if ($Uri -like '*$batch') {
        $reqs = ($Body | ConvertFrom-Json).requests
        $responses = foreach ($r in $reqs) {
            switch -Wildcard ($r.url) {
                '/groups/g1/*' { @{ id = $r.id; status = 200; body = @{ value = @(@{ id = 'm1' }, @{ id = 'm2' }); '@odata.nextLink' = "$GraphBase/page2-g1" } } }
                '/groups/g2/*' { @{ id = $r.id; status = 404; body = @{ error = @{ code = 'Request_ResourceNotFound' } } } }
                '/groups/g3/*' { @{ id = $r.id; status = 400; body = @{ error = @{ code = 'AadPremiumLicenseRequired' } } } }
                '/groups/bad/*' { @{ id = $r.id; status = 403; body = @{ error = @{ code = 'Authorization_RequestDenied' } } } }
                default        { @{ id = $r.id; status = 200; body = @{ value = @(@{ id = 'x' }) } } }
            }
        }
        return @{ responses = @($responses) }
    }
    if ($Uri -like '*page2-g1') { return @{ value = @(@{ id = 'm3' }) } }
    if ($Uri -like '*/unlicensed*') { throw 'Response status code does not indicate success: BadRequest. AadPremiumLicenseRequired' }
    return @{ value = @() }
}

$fail = 0
function Check($name, $cond) { if ($cond) { "PASS $name" } else { "FAIL $name"; $script:fail++ } }
$paths = @('/groups/g1/members', '/groups/g2/members', '/groups/g3/members') + @(1..22 | ForEach-Object { "/groups/p$_/members" })
$res = Get-GraphChildren $paths
Check 'nextLink inside a batch response is followed (3 members)' (@($res['/groups/g1/members']).Count -eq 3)
Check 'deleted parent (404) counts as empty'                     (@($res['/groups/g2/members']).Count -eq 0)
Check 'unlicensed (400) counts as empty'                         (@($res['/groups/g3/members']).Count -eq 0)
Check 'more than 20 parents: all 25 answered'                    ($res.Count -eq 25)
Check 'second batch parsed (p22 has 1 child)'                    (@($res['/groups/p22/members']).Count -eq 1)
$threw = $false; try { $null = Get-GraphChildren @('/groups/bad/members') } catch { $threw = $_.Exception.Message -match '403' }
Check 'permission error (403) fails the type'                    $threw
Check 'top-level unlicensed list returns empty with -LicenseOptional' (@(Get-GraphAll '/unlicensed' -LicenseOptional).Count -eq 0)
$threw = $false; try { $null = Get-GraphAll '/unlicensed' } catch { $threw = $true }
Check 'top-level unlicensed list throws without -LicenseOptional' $threw
exit $fail
