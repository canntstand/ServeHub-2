# ServeHub-2 3.1.1 — Release Notes

Version 3.1.1 improves network delivery through Nginx, corrects the cAdvisor metric selection, and makes backup monitoring more accurate. The Vite dependency used by the GUI installer is also updated.

## Nginx and networking

- **Upstream connection reuse.** Nginx no longer sends `Connection: close` to upstream services for ordinary HTTP requests. This allows Nginx to reuse open connections instead of creating a new TCP connection for every request.
- **HTTP/2 and TLS.** HTTP/2 is enabled on HTTPS virtual hosts, and a shared TLS session cache is configured.
- **Selective gzip compression.** Compression is enabled for Homepage, Navidrome, Audiobookshelf, Nextcloud, Homebox, Prometheus, and Alertmanager. Compression remains disabled for Prometheus live notifications over SSE.

## Monitoring

- **Corrected cAdvisor metric set.** The full default disabled-metrics list is restored in both local and remote Compose configurations. This prevents additional metric families that are not needed by the core dashboards and alerts from being enabled unintentionally.
- Core CPU, memory, disk, filesystem, network, and OOM metrics remain available.

## Backups and alerting

- **Local backup failures are separated from S3 failures.** A metric now tracks the timestamp of the most recent actual off-site synchronization attempt. When the local Borgmatic stage fails and S3 synchronization is not started, no new S3 failure is recorded.
- **S3 notifications are consolidated.** `OffsiteBackupProblem` reports either a failed synchronization attempt or an S3 copy that is lagging behind the latest successful local backup.
- **Planned maintenance is accounted for.** Added `servehub_backup_in_progress` and `servehub_backup_in_progress_since_timestamp_seconds` metrics. The expected `WorkloadNginxDown` alert is suppressed while services are intentionally stopped for backup, for no more than 12 hours.
- **Duplicate notifications are reduced.** Alertmanager inhibits the general `BackupPipelineTooOld` notification while a more specific backup or service-restoration failure alert is active.

## GUI installer and CI

- Vite is updated to 7.3.8, which fixes a critical vulnerability in the previous version.
- Frontend build and dependency-audit checks pass with the updated version.

## Upgrade notes

- To apply the updated Nginx template, cAdvisor options, and backup tasks, run the Ansible deployment from this version on the relevant nodes.
- After updating, check the Nginx configuration (`nginx -t`), container status, core metrics, and Alertmanager notifications.
- Verify the new backup metrics and perform an actual restore test. A successful S3 synchronization alone does not verify that data can be restored.

This release does not require user-data format migrations or Docker volume deletion.
