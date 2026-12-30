# ServeHub-2 3.1.0 — Release Notes

Version 3.1.0 improves the Edge / Workload infrastructure with more reliable VPN recovery, clearer monitoring, an improved GUI installer, expanded CI validation, updated components, and removal of unused applications.

## Highlights

- **AmneziaWG moves to UDP 443.** The port is configured through `vpn_port` (default: `443`) and applied to wg-easy and the IPv4/IPv6 firewall rules. The temporary legacy UDP 51820 allowance has been removed.
- **Automatic VPN recovery on Workload.** Added `servehub-vpn-watchdog.service` and a timer that probes connectivity through `awg0`. After five consecutive failed checks, the watchdog restarts the `amnezia-client` container. A cooldown limits repeated restarts, and the planned Edge backup maintenance window is handled separately.
- **Improved monitoring across both nodes.** Prometheus rules distinguish Edge from Workload and suppress dependent alerts when a host or Workload Nginx is unavailable. The rule evaluation interval is now one minute.
- **Updated Homepage dashboard.** Added an Edge and Workload overview with CPU, RAM, root filesystem usage, and uptime metrics. Removed Homepage's Docker API integration.
- **Improved GUI installer.** Existing installations now have separate actions to use the current version or update it. Updates verify the downloaded project, preserve user configuration files, and keep a backup of the previous project directory. Installation cancellation is supported, and the installer UI has been redesigned.
- **Added a manual Edge data migration step.** Compatible data can be selectively copied from a previous VPS during migration. Edge and Workload data directories must remain separate.
- **Expanded CI validation.** Jobs now run in parallel, and checks cover both `main` and `dev`. Validation covers Ansible, Compose, YAML, Alloy, Prometheus, shell/firewall scripts, frontend, Go, dependencies, container images, and secrets in Git history.
- **Updated dependencies and container images.** Highlights include AdGuard Home 1.0.2 and its exporter 1.2.3, Prometheus 3.16.0, Grafana 13.4.0, Loki 3.7.11, Alertmanager 0.35.1, Blackbox Exporter 0.30.0, Homepage 2.9.1, and Hermes Agent 0.23.6. Wails and Go modules were updated as well, including `golang.org/x/net` to 0.62.0.

## Removed components

- **Habitica** and MongoDB have been removed from Compose, Nginx, Ansible, Homepage, CI, and documentation.
- **Actual Budget** has been removed from Compose, Nginx, Ansible, Homepage, monitoring, CI, and documentation.

On the next Ansible deployment, obsolete containers will be removed as Compose orphans. The `apps-data/habitica-db/` and `apps-data/actual-budget/` directories are not automatically deleted.

## Upgrade notes

- **Before deploying Edge, make sure wg-easy and every client profile use UDP 443.** The firewall no longer allows legacy UDP 51820, so clients configured with the old port will not connect.
- To update an existing deployment, use the GUI installer and run the Ansible deployment without Bootstrap when the servers have already been prepared.
- The new manual Edge step is intended for migrations from another or previous server. Do not copy data again when it is already present in the current `apps-data/` directory.
- Back up `apps-data/`, `PersonalData/`, and secrets before updating. After deployment, verify VPN connectivity, containers, Prometheus targets, alert delivery, and backups.

For installation, operations, and recovery instructions, see the [documentation index](docs/README.md).
