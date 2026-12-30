# ServeHub-2 3.2.0 — Release Notes

Version 3.2.0 updates the project's applications and tooling, adjusts container memory limits, and fixes several issues affecting Hermes and TLS certificate renewal.

## Highlights

- **Updated user-facing applications.** Nextcloud is upgraded to 35, Audiobookshelf to 3.0.1, and Gitea to 29.0.0.
- **Updated infrastructure and monitoring services.** Notable updates include AdGuard Home 1.0.3, Prometheus 3.17.0, Grafana 13.4.1, Grafana Alloy 1.23.0, and cAdvisor 0.62.0. Homepage, Navidrome, Vaultwarden, and Nginx Prometheus Exporter are updated as well.
- **Adjusted container memory limits.** Excessive limits were reduced for several services, while more memory was allocated to Gitea and Hermes. Limits are now closer to observed service requirements.
- **Fixed Hermes Agent container permissions and memory allocation.** Added the `FOWNER` capability for file operations and increased the container memory limit from 1 GB to 2 GB.
- **Improved TLS certificate renewal timing.** The renewal script now starts renewal when a certificate has less than 40 days remaining, instead of 30 days. This provides additional margin before the monitoring warning threshold.
- **Updated GUI installer tooling.** Vite is upgraded to 8.4.6 and pnpm to 12.31.0. Wails is updated to 2.17.7 along with related Go modules.
- **Updated build and deployment tools.** Updates include Certbot 5.12.1, Alpine 3.24.4, the Ansible `community.docker` collection 5.4.2, Python dependencies, and CI tools.

## Security checks

The CI container-image checks were updated. The known critical Trivy findings affecting `advplyr/audiobookshelf:3.0.1` and `nextcloud:35-apache` were added to the non-blocking allowlist. These exceptions only prevent the findings from blocking CI; they do not remediate the vulnerabilities. Actual fixes depend on updated base images and packages from their maintainers.

## Upgrade notes

- **Nextcloud 34 → 35 is a major upgrade.** Back up the PostgreSQL database, the Nextcloud application directory, and user data before upgrading. Do not interrupt the database migration. Rolling back requires restoring a consistent backup; reverting the Docker image tag alone is not sufficient.
- **Audiobookshelf 2 → 3 is a major upgrade.** Back up the application configuration and data before upgrading.
- After deployment, verify container health, access to Nextcloud, Audiobookshelf, and Gitea, Hermes operation, TLS certificate renewal, and the main monitoring metrics.
- An existing Compose-based installation does not require rerunning the GUI installer to apply ordinary image and Compose updates. Update the repository to the intended version and apply the Compose changes as described in the [operations guide](../docs/OPERATIONS.md). If an update affects Ansible configuration or a Dockerfile, perform the corresponding deployment or build steps.

For installation, operations, and recovery instructions, see the [documentation index](../docs/README.md).
