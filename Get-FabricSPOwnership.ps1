#Requires -Version 5.1
<#
.SYNOPSIS
    Scans all Fabric workspaces, items, and role assignments via the Fabric REST APIs,
    identifies where service principals have access, and generates an HTML report.

.DESCRIPTION
    Uses the Fabric REST APIs:
      - GET /v1/workspaces                              (list workspaces)
      - GET /v1/workspaces/{id}/items                   (items per workspace)
      - GET /v1/workspaces/{id}/roleAssignments         (role assignments per workspace)
    Authenticates via Azure CLI (az account get-access-token).
#>

$ErrorActionPreference = "Stop"

$reportPath = Join-Path $PSScriptRoot "FabricSPOwnershipReport.html"

# --- Auth ---
Write-Host "Acquiring access token via Azure CLI..." -ForegroundColor Cyan
$tokenJson = az account get-access-token --resource "https://api.fabric.microsoft.com" 2>&1
if ($LASTEXITCODE -ne 0) {
    Write-Error "Failed to get token. Run 'az login' first. Error: $tokenJson"
    return
}
$token = ($tokenJson | ConvertFrom-Json).accessToken
$headers = @{ Authorization = "Bearer $token" }

# --- Helper: paginated GET ---
function Invoke-FabricGet {
    param([string]$Uri)
    $allItems = @()
    $currentUri = $Uri
    do {
        $resp = Invoke-RestMethod -Uri $currentUri -Headers $headers -Method Get
        if ($resp.value) {
            $allItems += $resp.value
        }
        $currentUri = $resp.continuationUri
        if ($currentUri) { Start-Sleep -Milliseconds 200 }
    } while ($currentUri)
    return $allItems
}

# --- Fetch workspaces ---
Write-Host "Fetching workspaces..." -ForegroundColor Cyan
$workspaces = Invoke-FabricGet -Uri "https://api.fabric.microsoft.com/v1/workspaces"
Write-Host "  Found $($workspaces.Count) workspaces" -ForegroundColor Green

# --- For each workspace, fetch items + role assignments ---
$allItemRows = @()
$allRoleRows = @()
$allWorkspaceItems = @()
$wsIndex = 0

foreach ($ws in $workspaces) {
    $wsIndex++
    Write-Host "  [$wsIndex/$($workspaces.Count)] Scanning: $($ws.displayName)" -ForegroundColor Gray

    # Get items
    try {
        $items = Invoke-FabricGet -Uri "https://api.fabric.microsoft.com/v1/workspaces/$($ws.id)/items"
    } catch {
        Write-Warning "    Could not fetch items for $($ws.displayName): $($_.Exception.Message)"
        $items = @()
    }

    # Get role assignments
    try {
        $roles = Invoke-FabricGet -Uri "https://api.fabric.microsoft.com/v1/workspaces/$($ws.id)/roleAssignments"
    } catch {
        Write-Warning "    Could not fetch roles for $($ws.displayName): $($_.Exception.Message)"
        $roles = @()
    }

    # Collect role rows
    foreach ($role in $roles) {
        $p = $role.principal
        $allRoleRows += [PSCustomObject]@{
            WorkspaceName  = $ws.displayName
            WorkspaceId    = $ws.id
            PrincipalName  = $p.displayName
            PrincipalType  = $p.type
            PrincipalId    = $p.id
            AppId          = if ($p.servicePrincipalDetails) { $p.servicePrincipalDetails.aadAppId } else { "" }
            Role           = $role.role
            IsServicePrincipal = ($p.type -eq "ServicePrincipal")
        }
    }

    # Collect item rows, cross-referencing SP role holders for this workspace
    $spRolesInWs = $roles | Where-Object { $_.principal.type -eq "ServicePrincipal" }
    $hasSP = $spRolesInWs.Count -gt 0

    # Determine the owner(s) for non-SP items: highest-role non-SP principals
    $nonSpRolesInWs = $roles | Where-Object { $_.principal.type -ne "ServicePrincipal" }
    # Pick Admin first, then Member, then Contributor, then Viewer
    $ownerRole = $nonSpRolesInWs | Where-Object { $_.role -eq "Admin" } | Select-Object -First 1
    if (-not $ownerRole) { $ownerRole = $nonSpRolesInWs | Where-Object { $_.role -eq "Member" } | Select-Object -First 1 }
    if (-not $ownerRole) { $ownerRole = $nonSpRolesInWs | Select-Object -First 1 }
    $ownerName = if ($ownerRole) { $ownerRole.principal.displayName } else { "N/A" }
    $ownerType = if ($ownerRole) { $ownerRole.principal.type } else { "Unknown" }
    $ownerRoleName = if ($ownerRole) { $ownerRole.role } else { "" }

    foreach ($item in $items) {
        # Track every item across all workspaces
        $allWorkspaceItems += [PSCustomObject]@{
            WorkspaceName  = $ws.displayName
            WorkspaceId    = $ws.id
            ItemName       = $item.displayName
            ItemType       = $item.type
            ItemId         = $item.id
            HasSPAccess    = $hasSP
            OwnerName      = $ownerName
            OwnerType      = $ownerType
            OwnerRole      = $ownerRoleName
        }

        foreach ($spRole in $spRolesInWs) {
            $p = $spRole.principal
            $allItemRows += [PSCustomObject]@{
                WorkspaceName  = $ws.displayName
                WorkspaceId    = $ws.id
                ItemName       = $item.displayName
                ItemType       = $item.type
                ItemId         = $item.id
                PrincipalName  = $p.displayName
                PrincipalType  = "ServicePrincipal"
                PrincipalId    = $p.id
                AppId          = if ($p.servicePrincipalDetails) { $p.servicePrincipalDetails.aadAppId } else { "" }
                Role           = $spRole.role
            }
        }
    }

    Start-Sleep -Milliseconds 100  # gentle rate limiting
}

# --- Summary stats ---
$spRoles         = $allRoleRows | Where-Object { $_.IsServicePrincipal }
$uniqueSPs       = ($spRoles | Select-Object -Property PrincipalId -Unique).Count
$affectedWSCount = ($spRoles | Select-Object -Property WorkspaceId -Unique).Count
$spItemCount     = $allItemRows.Count
$nonSpItems      = $allWorkspaceItems | Where-Object { -not $_.HasSPAccess }
$totalItemCount  = $allWorkspaceItems.Count
$nonSpItemCount  = $nonSpItems.Count

Write-Host "`nSummary:" -ForegroundColor Cyan
Write-Host "  Workspaces scanned:     $($workspaces.Count)"
Write-Host "  Workspaces with SP access: $affectedWSCount" -ForegroundColor Yellow
Write-Host "  Unique SPs found:       $uniqueSPs" -ForegroundColor Yellow
Write-Host "  Items accessible to SPs: $spItemCount" -ForegroundColor Yellow

# Group for charts
$spByWorkspace = $spRoles | Group-Object -Property WorkspaceName | Sort-Object -Property Count -Descending
$spByPrincipal = $spRoles | Group-Object -Property PrincipalName | Sort-Object -Property Count -Descending
$spItemsByWs   = $allItemRows | Group-Object -Property WorkspaceName | Sort-Object -Property Count -Descending

# --- Generate HTML ---
$timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"

$html = @"
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>Fabric Service Principal Ownership Report</title>
<style>
  :root { --accent: #0078d4; --warn: #d83b01; --bg: #f5f5f5; --card: #fff; }
  * { box-sizing: border-box; margin: 0; padding: 0; }
  body { font-family: 'Segoe UI', system-ui, sans-serif; background: var(--bg); color: #333; line-height: 1.5; }
  .container { max-width: 1400px; margin: 0 auto; padding: 24px; }
  h1 { color: var(--accent); margin-bottom: 4px; font-size: 1.6rem; }
  .subtitle { color: #666; margin-bottom: 24px; font-size: 0.9rem; }
  .cards { display: grid; grid-template-columns: repeat(auto-fit, minmax(180px, 1fr)); gap: 16px; margin-bottom: 28px; }
  .card { background: var(--card); border-radius: 8px; padding: 20px; box-shadow: 0 1px 3px rgba(0,0,0,0.1); text-align: center; }
  .card .num { font-size: 2rem; font-weight: 700; color: var(--accent); }
  .card.warn .num { color: var(--warn); }
  .card .label { font-size: 0.85rem; color: #666; margin-top: 4px; }
  .section { background: var(--card); border-radius: 8px; padding: 20px; margin-bottom: 20px; box-shadow: 0 1px 3px rgba(0,0,0,0.1); }
  .section h2 { font-size: 1.1rem; color: var(--accent); margin-bottom: 12px; border-bottom: 2px solid #e0e0e0; padding-bottom: 8px; }
  table { width: 100%; border-collapse: collapse; font-size: 0.85rem; }
  th { background: #f0f0f0; padding: 10px 12px; text-align: left; font-weight: 600; border-bottom: 2px solid #ddd; position: sticky; top: 0; }
  td { padding: 8px 12px; border-bottom: 1px solid #eee; }
  tr:hover td { background: #f8f8f8; }
  .badge { display: inline-block; padding: 2px 8px; border-radius: 12px; font-size: 0.75rem; font-weight: 600; }
  .badge-sp { background: #fde7e0; color: #a4262c; }
  .badge-admin { background: #fde7e0; color: #a4262c; }
  .badge-member { background: #fff4ce; color: #797600; }
  .badge-contributor { background: #e0e8f0; color: #004578; }
  .badge-viewer { background: #e0f2e9; color: #107c10; }
  .filter-bar { margin-bottom: 16px; display: flex; gap: 12px; align-items: center; flex-wrap: wrap; }
  .filter-bar input { padding: 8px 12px; border: 1px solid #ccc; border-radius: 4px; font-size: 0.85rem; min-width: 250px; }
  .filter-bar select { padding: 8px 12px; border: 1px solid #ccc; border-radius: 4px; font-size: 0.85rem; }
  .count-tag { background: var(--accent); color: #fff; font-size: 0.75rem; padding: 2px 8px; border-radius: 10px; margin-left: 8px; }
  .bar-chart { margin: 8px 0; }
  .bar-row { display: flex; align-items: center; margin-bottom: 6px; }
  .bar-label { width: 280px; font-size: 0.82rem; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .bar-track { flex: 1; background: #eee; border-radius: 4px; height: 22px; margin: 0 8px; }
  .bar-fill { background: var(--warn); border-radius: 4px; height: 100%; min-width: 2px; }
  .bar-val { width: 40px; font-size: 0.82rem; text-align: right; font-weight: 600; }
  .tab-btns { display: flex; gap: 0; margin-bottom: 0; }
  .tab-btn { padding: 10px 20px; background: #e0e0e0; border: none; cursor: pointer; font-size: 0.85rem; font-weight: 600; border-radius: 4px 4px 0 0; }
  .tab-btn.active { background: var(--card); color: var(--accent); border-bottom: 2px solid var(--accent); }
  .tab-content { display: none; }
  .tab-content.active { display: block; }
  .scroll-table { max-height: 600px; overflow-y: auto; }
  footer { text-align: center; color: #999; font-size: 0.8rem; margin-top: 20px; }
</style>
</head>
<body>
<div class="container">
  <h1>&#128274; Fabric Service Principal Ownership Report</h1>
  <p class="subtitle">Generated: $timestamp | Scanned via Fabric REST API (workspaces, items, role assignments)</p>

  <div class="cards">
    <div class="card"><div class="num">$($workspaces.Count)</div><div class="label">Workspaces Scanned</div></div>
    <div class="card"><div class="num">$totalItemCount</div><div class="label">Total Items</div></div>
    <div class="card warn"><div class="num">$affectedWSCount</div><div class="label">Workspaces w/ SP Access</div></div>
    <div class="card warn"><div class="num">$uniqueSPs</div><div class="label">Unique Service Principals</div></div>
    <div class="card warn"><div class="num">$($spRoles.Count)</div><div class="label">SP Role Assignments</div></div>
    <div class="card warn"><div class="num">$spItemCount</div><div class="label">Items Accessible to SPs</div></div>
    <div class="card"><div class="num">$nonSpItemCount</div><div class="label">Items Not Owned by SPs</div></div>
  </div>

  <!-- SP Workspace Role Assignments by Workspace -->
  <div class="section">
    <h2>Service Principal Role Assignments by Workspace</h2>
    <div class="bar-chart">
"@

$maxWsCount = if ($spByWorkspace.Count -gt 0) { ($spByWorkspace | Select-Object -First 1).Count } else { 1 }
foreach ($g in ($spByWorkspace | Select-Object -First 20)) {
    $pct = [math]::Round(($g.Count / $maxWsCount) * 100)
    $html += "      <div class='bar-row'><div class='bar-label' title='$([System.Net.WebUtility]::HtmlEncode($g.Name))'>$([System.Net.WebUtility]::HtmlEncode($g.Name))</div><div class='bar-track'><div class='bar-fill' style='width:${pct}%'></div></div><div class='bar-val'>$($g.Count)</div></div>`n"
}
if ($spByWorkspace.Count -eq 0) {
    $html += "      <p style='color:#666; font-style:italic;'>No service principals found in any workspace.</p>`n"
}

$html += @"
    </div>
  </div>

  <!-- Items Accessible by SP, by Workspace -->
  <div class="section">
    <h2>Items Accessible to Service Principals by Workspace</h2>
    <div class="bar-chart">
"@

$maxItemCount = if ($spItemsByWs.Count -gt 0) { ($spItemsByWs | Select-Object -First 1).Count } else { 1 }
foreach ($g in ($spItemsByWs | Select-Object -First 20)) {
    $pct = [math]::Round(($g.Count / $maxItemCount) * 100)
    $html += "      <div class='bar-row'><div class='bar-label' title='$([System.Net.WebUtility]::HtmlEncode($g.Name))'>$([System.Net.WebUtility]::HtmlEncode($g.Name))</div><div class='bar-track'><div class='bar-fill' style='width:${pct}%'></div></div><div class='bar-val'>$($g.Count)</div></div>`n"
}
if ($spItemsByWs.Count -eq 0) {
    $html += "      <p style='color:#666; font-style:italic;'>No items accessible to service principals found.</p>`n"
}

$html += @"
    </div>
  </div>

  <!-- Detail tables with tabs -->
  <div class="section">
    <div class="tab-btns">
      <button class="tab-btn active" onclick="showTab('roles')">SP Workspace Role Assignments <span class="count-tag">$($spRoles.Count)</span></button>
      <button class="tab-btn" onclick="showTab('items')">Items Accessible to SPs <span class="count-tag">$spItemCount</span></button>
      <button class="tab-btn" onclick="showTab('nonsp')">Items Not Owned by SPs <span class="count-tag">$nonSpItemCount</span></button>
      <button class="tab-btn" onclick="showTab('allroles')">All Workspace Role Assignments <span class="count-tag">$($allRoleRows.Count)</span></button>
    </div>

    <!-- SP Workspace Role Assignments Tab -->
    <div id="tab-roles" class="tab-content active">
      <div class="filter-bar" style="margin-top:12px;">
        <input type="text" id="filterRoles" placeholder="Filter SP roles..." oninput="filterTable('rolesTable','filterRoles')">
      </div>
      <div class="scroll-table">
      <table id="rolesTable">
        <thead>
          <tr><th>Workspace</th><th>Service Principal</th><th>App ID</th><th>Role</th><th>Principal ID</th></tr>
        </thead>
        <tbody>
"@

foreach ($row in ($spRoles | Sort-Object WorkspaceName, PrincipalName)) {
    $wsEnc   = [System.Net.WebUtility]::HtmlEncode($row.WorkspaceName)
    $spEnc   = [System.Net.WebUtility]::HtmlEncode($row.PrincipalName)
    $appEnc  = [System.Net.WebUtility]::HtmlEncode($row.AppId)
    $idEnc   = [System.Net.WebUtility]::HtmlEncode($row.PrincipalId)
    $roleEnc = [System.Net.WebUtility]::HtmlEncode($row.Role)
    $roleBadge = switch ($row.Role) {
        "Admin"       { "badge-admin" }
        "Member"      { "badge-member" }
        "Contributor" { "badge-contributor" }
        "Viewer"      { "badge-viewer" }
        default       { "badge-sp" }
    }
    $html += "          <tr><td>$wsEnc</td><td>$spEnc</td><td style='font-size:0.75rem'>$appEnc</td><td><span class='badge $roleBadge'>$roleEnc</span></td><td style='font-size:0.75rem'>$idEnc</td></tr>`n"
}

$html += @"
        </tbody>
      </table>
      </div>
    </div>

    <!-- Items Accessible to SPs Tab -->
    <div id="tab-items" class="tab-content">
      <div class="filter-bar" style="margin-top:12px;">
        <input type="text" id="filterItems" placeholder="Filter items..." oninput="filterTable('itemsTable','filterItems')">
      </div>
      <div class="scroll-table">
      <table id="itemsTable">
        <thead>
          <tr><th>Workspace</th><th>Item Name</th><th>Item Type</th><th>Service Principal</th><th>SP Role</th><th>App ID</th></tr>
        </thead>
        <tbody>
"@

foreach ($row in ($allItemRows | Sort-Object WorkspaceName, ItemName, PrincipalName)) {
    $wsEnc   = [System.Net.WebUtility]::HtmlEncode($row.WorkspaceName)
    $nameEnc = [System.Net.WebUtility]::HtmlEncode($row.ItemName)
    $typeEnc = [System.Net.WebUtility]::HtmlEncode($row.ItemType)
    $spEnc   = [System.Net.WebUtility]::HtmlEncode($row.PrincipalName)
    $roleEnc = [System.Net.WebUtility]::HtmlEncode($row.Role)
    $appEnc  = [System.Net.WebUtility]::HtmlEncode($row.AppId)
    $roleBadge = switch ($row.Role) {
        "Admin"       { "badge-admin" }
        "Member"      { "badge-member" }
        "Contributor" { "badge-contributor" }
        "Viewer"      { "badge-viewer" }
        default       { "badge-sp" }
    }
    $html += "          <tr><td>$wsEnc</td><td>$nameEnc</td><td>$typeEnc</td><td>$spEnc</td><td><span class='badge $roleBadge'>$roleEnc</span></td><td style='font-size:0.75rem'>$appEnc</td></tr>`n"
}

$html += @"
        </tbody>
      </table>
      </div>
    </div>

    <!-- Items Not Owned by SPs Tab -->
    <div id="tab-nonsp" class="tab-content">
      <div class="filter-bar" style="margin-top:12px;">
        <input type="text" id="filterNonSP" placeholder="Filter non-SP items..." oninput="filterTable('nonspTable','filterNonSP')">
      </div>
      <div class="scroll-table">
      <table id="nonspTable">
        <thead>
          <tr><th>Workspace</th><th>Item Name</th><th>Item Type</th><th>Owner</th><th>Owner Type</th><th>Owner Role</th></tr>
        </thead>
        <tbody>
"@

foreach ($row in ($nonSpItems | Sort-Object WorkspaceName, ItemName)) {
    $wsEnc    = [System.Net.WebUtility]::HtmlEncode($row.WorkspaceName)
    $nameEnc  = [System.Net.WebUtility]::HtmlEncode($row.ItemName)
    $typeEnc  = [System.Net.WebUtility]::HtmlEncode($row.ItemType)
    $ownerEnc = [System.Net.WebUtility]::HtmlEncode($row.OwnerName)
    $oTypeEnc = [System.Net.WebUtility]::HtmlEncode($row.OwnerType)
    $oRoleEnc = [System.Net.WebUtility]::HtmlEncode($row.OwnerRole)
    $typeBadge = switch ($row.OwnerType) {
        "User"   { "badge-viewer" }
        "Group"  { "badge-contributor" }
        default  { "" }
    }
    $roleBadge = switch ($row.OwnerRole) {
        "Admin"       { "badge-admin" }
        "Member"      { "badge-member" }
        "Contributor" { "badge-contributor" }
        "Viewer"      { "badge-viewer" }
        default       { "" }
    }
    $html += "          <tr><td>$wsEnc</td><td>$nameEnc</td><td>$typeEnc</td><td>$ownerEnc</td><td><span class='badge $typeBadge'>$oTypeEnc</span></td><td><span class='badge $roleBadge'>$oRoleEnc</span></td></tr>`n"
}

$html += @"
        </tbody>
      </table>
      </div>
    </div>

    <!-- All Workspace Role Assignments Tab -->
    <div id="tab-allroles" class="tab-content">
      <div class="filter-bar" style="margin-top:12px;">
        <input type="text" id="filterAllRoles" placeholder="Filter all roles..." oninput="filterTable('allRolesTable','filterAllRoles')">
        <select id="typeFilterAll" onchange="filterTable('allRolesTable','filterAllRoles')">
          <option value="">All Principal Types</option>
          <option value="ServicePrincipal">ServicePrincipal</option>
          <option value="User">User</option>
          <option value="Group">Group</option>
        </select>
      </div>
      <div class="scroll-table">
      <table id="allRolesTable">
        <thead>
          <tr><th>Workspace</th><th>Principal Name</th><th>Principal Type</th><th>Role</th><th>Principal ID</th></tr>
        </thead>
        <tbody>
"@

foreach ($row in ($allRoleRows | Sort-Object WorkspaceName, PrincipalType, PrincipalName)) {
    $wsEnc   = [System.Net.WebUtility]::HtmlEncode($row.WorkspaceName)
    $nameEnc = [System.Net.WebUtility]::HtmlEncode($row.PrincipalName)
    $typeEnc = $row.PrincipalType
    $roleEnc = [System.Net.WebUtility]::HtmlEncode($row.Role)
    $idEnc   = [System.Net.WebUtility]::HtmlEncode($row.PrincipalId)
    $typeBadge = switch ($typeEnc) {
        "ServicePrincipal" { "badge-sp" }
        "User"   { "badge-viewer" }
        "Group"  { "badge-contributor" }
        default  { "" }
    }
    $roleBadge = switch ($row.Role) {
        "Admin"       { "badge-admin" }
        "Member"      { "badge-member" }
        "Contributor" { "badge-contributor" }
        "Viewer"      { "badge-viewer" }
        default       { "" }
    }
    $html += "          <tr><td>$wsEnc</td><td>$nameEnc</td><td><span class='badge $typeBadge'>$typeEnc</span></td><td><span class='badge $roleBadge'>$roleEnc</span></td><td style='font-size:0.75rem'>$idEnc</td></tr>`n"
}

$html += @"
        </tbody>
      </table>
      </div>
    </div>
  </div>

  <footer>Fabric REST API &mdash; Service Principal Ownership Report &mdash; $timestamp</footer>
</div>
<script>
function showTab(name) {
  document.querySelectorAll('.tab-content').forEach(t => t.classList.remove('active'));
  document.querySelectorAll('.tab-btn').forEach(b => b.classList.remove('active'));
  document.getElementById('tab-' + name).classList.add('active');
  event.target.closest('.tab-btn')?.classList.add('active');
}
function filterTable(tableId, inputId) {
  const text = document.getElementById(inputId).value.toLowerCase();
  const typeVal = document.getElementById('typeFilterAll')?.value || '';
  const rows = document.getElementById(tableId).querySelectorAll('tbody tr');
  rows.forEach(r => {
    const cells = r.textContent.toLowerCase();
    const matchesText = cells.includes(text);
    const matchesType = !typeVal || cells.includes(typeVal.toLowerCase());
    r.style.display = (matchesText && matchesType) ? '' : 'none';
  });
}
</script>
</body>
</html>
"@

# --- Write report ---
$html | Out-File -FilePath $reportPath -Encoding utf8
Write-Host "`nReport generated: $reportPath" -ForegroundColor Green
Write-Host "  Workspaces scanned:      $($workspaces.Count)"
Write-Host "  Workspaces w/ SP access: $affectedWSCount" -ForegroundColor Yellow
Write-Host "  Unique SPs:              $uniqueSPs" -ForegroundColor Yellow
Write-Host "  SP role assignments:     $($spRoles.Count)" -ForegroundColor Yellow
Write-Host "  Items accessible to SPs: $spItemCount" -ForegroundColor Yellow

# Open the report
Start-Process $reportPath
