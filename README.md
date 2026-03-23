# Fabric Service Principal Ownership Report

Scans all Microsoft Fabric workspaces you have access to and generates an HTML report showing where service principals have role assignments and which items they can access.

## What It Does

- Lists all workspaces, items, and role assignments via the Fabric REST API
- Identifies service principals with workspace roles (Admin, Member, Contributor, Viewer)
- Cross-references items in those workspaces to show what SPs can access
- Shows items **not** owned by service principals along with their actual owners
- Generates an interactive HTML report with filtering and tabbed views

## Prerequisites

- **Azure CLI** installed and authenticated (`az login`)
- PowerShell 5.1+

## Permissions

The script uses the standard Fabric REST APIs (not Admin APIs), so the results are scoped to what the signed-in identity can see.

| Requirement | Details |
|-------------|---------|
| **Minimum workspace role** | **Viewer** or higher on each workspace you want to scan. The script can only discover workspaces and items where you have at least Viewer access. |
| **Role assignments visibility** | Reading `/v1/workspaces/{id}/roleAssignments` requires **Admin** role on the workspace, or the calling identity must be a Fabric admin. If the caller is a Viewer/Contributor/Member, the role assignment call may return only their own entry. |
| **Fabric admin (optional)** | A **Fabric administrator** will see all workspaces in the tenant and full role assignment details for every workspace. This gives the most complete report. |
| **Azure CLI scope** | The script requests a token for `https://api.fabric.microsoft.com`. No additional API permissions or app registrations are needed — it uses delegated (user) auth via `az account get-access-token`. |

### For the most complete report

Run the script as a **Fabric administrator**. This ensures:
- All tenant workspaces are returned (not just ones you're a member of)
- Full role assignment lists are visible for every workspace
- All items across the tenant are captured

### For a scoped report

Any user can run the script, but results will be limited to workspaces where they have access. This is useful for team-level or self-service auditing.

## Usage

```powershell
.\Get-FabricSPOwnership.ps1
```

The script will:
1. Acquire a token via `az account get-access-token`
2. Scan all workspaces, items, and role assignments
3. Generate `FabricSPOwnershipReport.html` in the same folder
4. Automatically open the report in your default browser

## Report Contents

| Section | Description |
|---------|-------------|
| **Summary Cards** | Workspace count, SP counts, item totals |
| **Bar Charts** | SP role assignments by workspace, items accessible to SPs by workspace |
| **SP Workspace Role Assignments** | Every service principal with a workspace role, including App ID and role level |
| **Items Accessible to SPs** | Items in workspaces where SPs have access, with SP name and role |
| **Items Not Owned by SPs** | Items in workspaces without SP access, showing the workspace owner |
| **All Workspace Role Assignments** | Full view of all principals (Users, Groups, SPs) with type filtering |

All tables support text search filtering.

## APIs Used

| Endpoint | Purpose |
|----------|---------|
| `GET /v1/workspaces` | List workspaces |
| `GET /v1/workspaces/{id}/items` | List items per workspace |
| `GET /v1/workspaces/{id}/roleAssignments` | List role assignments per workspace |

## Output

- **FabricSPOwnershipReport.html** — Self-contained HTML report (no external dependencies)
