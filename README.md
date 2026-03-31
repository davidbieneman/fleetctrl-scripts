# FleetCTRL Default Scripts

Default automation scripts for [FleetCTRL](https://github.com/davidbieneman/fleetctrl) — Azure Virtual Desktop & Windows 365 management platform.

## Structure

Scripts are organized by category:

| Folder | Description |
|--------|-------------|
| `capture/` | Pre-sysprep and capture pipeline scripts |
| `environment/` | Environment checks (pending reboot, disk, .NET, ports) |
| `fslogix/` | FSLogix profile management, diagnostics, and repair |
| `general/` | General-purpose cleanup and repair scripts |
| `install-reinstall/` | AVD agent installation and reinstallation |
| `log-collection/` | Log collection and diagnostics |
| `maintenance/` | Scheduled maintenance (Windows Update, Defender, FSLogix) |
| `registration-fix/` | AVD agent registration repair |
| `session-management/` | Session logoff and management |
| `soft-fix/` | Service restarts and delayed start fixes |
| `stack-sxs-fix/` | Side-by-side stack and registry fixes |
| `toolkit/` | General diagnostic toolkit |

## Script Template

Each script uses the FleetCTRL Automation Library template format:

```powershell
# Name: Script Display Name
# Description: What this script does
# Category: Maintenance
# Run On: on_demand
# Execution Mode: serial
# Timeout: 300
# Parameters: [{"name":"Force","type":"switch","default":false,"required":false,"description":"Force the operation"}]

# --- Script body below ---
# PowerShell script content here
```

## Usage

Add this repo in FleetCTRL Settings → GitHub Connections with **Import Into: Automation Library**. Scripts will sync into your Automation Library automatically.

## License

Proprietary — Liquidware, Inc.
