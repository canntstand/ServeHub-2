#!/usr/bin/env bash
set -uo pipefail

METRICS_DIR="${SERVEHUB_BORGMATIC_METRICS_DIR:-/var/lib/node_exporter/textfile_collector}"
METRICS_FILE="${METRICS_DIR%/}/borgmatic.prom"
BACKUP_IN_PROGRESS_METRIC_FILE="${METRICS_DIR%/}/backup_in_progress.prom"
BORGMATIC_CONFIG="${SERVEHUB_BORGMATIC_CONFIG:-/etc/borgmatic/config.yaml}"
BORG_REPOSITORY="${SERVEHUB_BORG_REPOSITORY:-}"
RCLONE_CONFIG="${SERVEHUB_RCLONE_CONFIG:-/etc/servehub/rclone.conf}"
RCLONE_REMOTE_PATH="${SERVEHUB_RCLONE_REMOTE_PATH:-}"
COMPOSE_DIR="${SERVEHUB_COMPOSE_DIR:-}"
COMPOSE_FILE="${SERVEHUB_COMPOSE_FILE:-}"
KEEP_SERVICES_RAW="${SERVEHUB_BACKUP_KEEP_SERVICES:-}"
STOP_TIMEOUT="${SERVEHUB_BACKUP_STOP_TIMEOUT:-120}"
RESTORE_TIMEOUT="${SERVEHUB_BACKUP_RESTORE_TIMEOUT:-180}"
BACKUP_ROLE="${SERVEHUB_BACKUP_ROLE:-unknown}"

if ! [[ "$STOP_TIMEOUT" =~ ^[1-9][0-9]*$ && "$RESTORE_TIMEOUT" =~ ^[1-9][0-9]*$ ]]; then
    echo "[ERROR] Backup stop and restore timeouts must be positive integers." >&2
    exit 64
fi

if ! mkdir -p "$METRICS_DIR"; then
    echo "[ERROR] Cannot create metrics directory: $METRICS_DIR" >&2
    exit 70
fi

previous_metric() {
    local metric="$1"
    local value=""
    if [[ -r "$METRICS_FILE" ]]; then
        value="$(awk -v metric="$metric" '$1 == metric { print $2; exit }' "$METRICS_FILE")"
    fi
    if [[ "$value" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
        printf '%s' "$value"
    else
        printf '0'
    fi
}

write_backup_in_progress_metric() {
    local value="$1"
    local timestamp=0
    local temporary_file

    if [[ "$value" != "0" && "$value" != "1" ]]; then
        echo "[ERROR] Invalid backup-in-progress metric value: $value" >&2
        return 64
    fi

    if (( value == 1 )); then
        timestamp="$(date +%s)"
    fi

    if ! temporary_file="$(mktemp "${BACKUP_IN_PROGRESS_METRIC_FILE}.tmp.XXXXXX")"; then
        echo "[ERROR] Cannot create temporary backup state metrics file." >&2
        return 1
    fi

    if ! cat > "$temporary_file" <<EOF
# HELP servehub_backup_in_progress Whether Compose services are intentionally stopped for a backup.
# TYPE servehub_backup_in_progress gauge
servehub_backup_in_progress $value
# HELP servehub_backup_in_progress_since_timestamp_seconds Unix timestamp when the current backup maintenance window began.
# TYPE servehub_backup_in_progress_since_timestamp_seconds gauge
servehub_backup_in_progress_since_timestamp_seconds $timestamp
EOF
    then
        rm -f "$temporary_file"
        echo "[ERROR] Cannot write backup state metrics." >&2
        return 1
    fi

    if ! chmod 0644 "$temporary_file" || ! mv -f "$temporary_file" "$BACKUP_IN_PROGRESS_METRIC_FILE"; then
        rm -f "$temporary_file"
        echo "[ERROR] Cannot publish backup state metrics." >&2
        return 1
    fi
}

clear_backup_in_progress() {
    if (( BACKUP_IN_PROGRESS == 0 )); then
        return 0
    fi

    if ! write_backup_in_progress_metric 0; then
        if ! rm -f "$BACKUP_IN_PROGRESS_METRIC_FILE"; then
            return 1
        fi
    fi

    BACKUP_IN_PROGRESS=0
}

LAST_BORG_SUCCESS="$(previous_metric servehub_borgmatic_backup_last_success_timestamp_seconds)"
LAST_OFFSITE_SUCCESS="$(previous_metric servehub_offsite_backup_last_success_timestamp_seconds)"
LAST_OFFSITE_ATTEMPT="$(previous_metric servehub_offsite_backup_last_attempt_timestamp_seconds)"
LAST_PIPELINE_SUCCESS="$(previous_metric servehub_backup_pipeline_last_success_timestamp_seconds)"
LAST_RUN_TIMESTAMP=0
BORG_STATUS=1
OFFSITE_STATUS="$(previous_metric servehub_offsite_backup_last_run_success)"
OFFSITE_ATTEMPTED=0
STACK_RESTORE_STATUS=1
PIPELINE_STATUS=1
PIPELINE_SUCCESS=0
STACK_START_NEEDED=0
BACKUP_IN_PROGRESS=0
METRICS_PUBLISHED=0
RUNNING_SERVICES=()
STOP_SERVICES=()
LOCK_FILE="/run/lock/servehub-borgmatic-${BACKUP_ROLE}.lock"

exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    echo "[ERROR] Another ServeHub backup pipeline is already running for role '$BACKUP_ROLE'." >&2
    exit 75
fi

restore_services() {
    if (( STACK_START_NEEDED == 0 )); then
        return 0
    fi

    if [[ -z "$COMPOSE_DIR" || -z "$COMPOSE_FILE" || ${#RUNNING_SERVICES[@]} -eq 0 ]]; then
        STACK_START_NEEDED=0
        STACK_RESTORE_STATUS=1
        return 0
    fi

    local attempt
    for attempt in 1 2 3; do
        if (cd "$COMPOSE_DIR" && docker compose -f "$COMPOSE_FILE" up -d --no-recreate --wait --wait-timeout "$RESTORE_TIMEOUT" "${RUNNING_SERVICES[@]}"); then
            STACK_START_NEEDED=0
            STACK_RESTORE_STATUS=1
            echo "[INFO] Previously running Compose services are back up." >&2
            return 0
        fi
        echo "[WARN] Compose restoration attempt $attempt/3 failed." >&2
        sleep 5
    done

    STACK_RESTORE_STATUS=0
    echo "[ERROR] Failed to restart previously running Compose services after three attempts." >&2
    return 1
}

on_exit() {
    local original_status=$?
    local retried_restore=0
    trap - EXIT

    if (( STACK_START_NEEDED )); then
        retried_restore=1
        restore_services >/dev/null 2>&1 || true
    fi

    if (( BACKUP_IN_PROGRESS )); then
        if ! clear_backup_in_progress; then
            echo "[ERROR] Could not clear the backup-in-progress metric during exit cleanup." >&2
            original_status=70
        fi
    fi

    if (( retried_restore && METRICS_PUBLISHED )); then
        LAST_RUN_TIMESTAMP="$(date +%s)"
        if (( BORG_STATUS == 0 && OFFSITE_STATUS == 1 && STACK_RESTORE_STATUS == 1 )); then
            PIPELINE_STATUS=0
            PIPELINE_SUCCESS=1
            LAST_PIPELINE_SUCCESS="$LAST_RUN_TIMESTAMP"
        else
            PIPELINE_STATUS=1
            PIPELINE_SUCCESS=0
        fi

        local temporary_file
        if temporary_file="$(mktemp "${METRICS_FILE}.tmp.XXXXXX")"; then
            if awk \
                -v stack="$STACK_RESTORE_STATUS" \
                -v pipeline="$PIPELINE_SUCCESS" \
                -v last_run="$LAST_RUN_TIMESTAMP" \
                -v last_success="$LAST_PIPELINE_SUCCESS" '
                $1 == "servehub_backup_stack_restore_success" { $2 = stack }
                $1 == "servehub_backup_pipeline_last_run_success" { $2 = pipeline }
                $1 == "servehub_backup_pipeline_last_run_timestamp_seconds" { $2 = last_run }
                $1 == "servehub_backup_pipeline_last_success_timestamp_seconds" { $2 = last_success }
                { print }
            ' "$METRICS_FILE" > "$temporary_file" \
                && chmod 0644 "$temporary_file" \
                && mv -f "$temporary_file" "$METRICS_FILE"; then
                original_status="$PIPELINE_STATUS"
            else
                rm -f "$temporary_file"
                echo "[ERROR] Could not update backup metrics after the final service restoration retry." >&2
                original_status=70
            fi
        else
            echo "[ERROR] Could not create temporary metrics file after service restoration retry." >&2
            original_status=70
        fi
    fi

    exit "$original_status"
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if ! write_backup_in_progress_metric 0; then
    echo "[ERROR] Cannot initialize the backup-in-progress metric; refusing to stop services." >&2
    exit 70
fi

repo_id_from_stream() {
    awk -F= '
        function trim(value) {
            sub(/^[[:space:]]+/, "", value)
            sub(/[[:space:]]+$/, "", value)
            return value
        }
        {
            line = $0
            sub(/^[[:space:]]+/, "", line)
            sub(/[[:space:]]+$/, "", line)
            if (line == "[repository]") {
                in_repository = 1
                next
            }
            if (substr(line, 1, 1) == "[") {
                in_repository = 0
            }
            if (in_repository) {
                key = trim($1)
                if (key == "id") {
                    print trim(substr($0, index($0, "=") + 1))
                    exit
                }
            }
        }
    '
}

offsite_destination_is_safe() {
    local local_repo_id remote_entries remote_config remote_repo_id

    if [[ ! -s "$BORG_REPOSITORY/config" ]]; then
        echo "[ERROR] Local Borg repository config is missing; refusing S3 synchronization." >&2
        return 1
    fi

    local_repo_id="$(repo_id_from_stream < "$BORG_REPOSITORY/config")"
    if [[ -z "$local_repo_id" ]]; then
        echo "[ERROR] Could not read the local Borg repository ID; refusing S3 synchronization." >&2
        return 1
    fi

    if ! remote_entries="$(/usr/bin/rclone --config "$RCLONE_CONFIG" lsf "$RCLONE_REMOTE_PATH")"; then
        echo "[ERROR] Could not list the configured S3 prefix; refusing synchronization." >&2
        return 1
    fi

    if [[ -z "$(printf '%s' "$remote_entries" | tr -d '[:space:]')" ]]; then
        echo "[INFO] S3 prefix is empty; allowing initial repository synchronization." >&2
        return 0
    fi

    if ! remote_config="$(/usr/bin/rclone --config "$RCLONE_CONFIG" cat "$RCLONE_REMOTE_PATH/config")"; then
        echo "[ERROR] S3 prefix is not empty but has no readable Borg config; refusing sync to avoid deleting unrelated or incomplete data." >&2
        return 1
    fi

    remote_repo_id="$(printf '%s\n' "$remote_config" | repo_id_from_stream)"
    if [[ -z "$remote_repo_id" || "$remote_repo_id" != "$local_repo_id" ]]; then
        echo "[ERROR] Local and S3 Borg repository IDs differ; refusing synchronization to protect the existing S3 contents." >&2
        return 1
    fi

    return 0
}

if [[ -z "$BORG_REPOSITORY" || -z "$RCLONE_REMOTE_PATH" || -z "$COMPOSE_DIR" || -z "$COMPOSE_FILE" ]]; then
    echo "[ERROR] Borg repository, S3 destination and Compose settings must be configured by Ansible." >&2
else
    RUNNING_SERVICES_OUTPUT="$(cd "$COMPOSE_DIR" && docker compose -f "$COMPOSE_FILE" ps --services --filter status=running)"
    DISCOVERY_STATUS=$?
    if (( DISCOVERY_STATUS != 0 )); then
        echo "[ERROR] Failed to inspect running Compose services; refusing to back up potentially changing data." >&2
    else
        while IFS= read -r service; do
            [[ -n "$service" ]] && RUNNING_SERVICES+=("$service")
        done <<< "$RUNNING_SERVICES_OUTPUT"

        read -r -a KEEP_SERVICES <<< "$KEEP_SERVICES_RAW"
        for service in "${RUNNING_SERVICES[@]}"; do
            keep=0
            for keep_service in "${KEEP_SERVICES[@]}"; do
                if [[ "$service" == "$keep_service" ]]; then
                    keep=1
                    break
                fi
            done
            if (( keep == 0 )); then
                STOP_SERVICES+=("$service")
            fi
        done

        if (( ${#STOP_SERVICES[@]} > 0 )); then
            BACKUP_IN_PROGRESS=1
            if ! write_backup_in_progress_metric 1; then
                echo "[ERROR] Cannot mark the planned backup maintenance window; refusing to stop services." >&2
                exit 70
            fi
            STACK_START_NEEDED=1
            if (cd "$COMPOSE_DIR" && docker compose -f "$COMPOSE_FILE" stop --timeout "$STOP_TIMEOUT" "${STOP_SERVICES[@]}"); then
                echo "[INFO] Stateful Compose services are stopped; network and metrics dependencies remain available." >&2
                /usr/local/bin/borgmatic --config "$BORGMATIC_CONFIG" --verbosity -1
                BORG_STATUS=$?
            else
                echo "[ERROR] Failed to stop the backup services; refusing to back up potentially changing data." >&2
            fi
            restore_services || true
            if (( STACK_START_NEEDED == 0 )); then
                if ! clear_backup_in_progress; then
                    echo "[ERROR] Could not clear the backup-in-progress metric after service restoration." >&2
                    exit 70
                fi
            fi
        else
            echo "[WARN] No services required stopping; running Borgmatic against the current on-disk data." >&2
            /usr/local/bin/borgmatic --config "$BORGMATIC_CONFIG" --verbosity -1
            BORG_STATUS=$?
        fi

        if (( BORG_STATUS == 0 )) && [[ ! -s "$BORG_REPOSITORY/config" ]]; then
            echo "[ERROR] Borgmatic returned success but the local repository config is missing." >&2
            BORG_STATUS=1
        fi

        if (( BORG_STATUS == 0 )); then
            # A local backup failure must not be reported as a new S3 sync failure.
            # Update off-site status and attempt time only when this stage is reached.
            OFFSITE_ATTEMPTED=1
            OFFSITE_STATUS=0
            LAST_OFFSITE_ATTEMPT="$(date +%s)"
            if offsite_destination_is_safe; then
                if /usr/bin/rclone --config "$RCLONE_CONFIG" sync \
                    --fast-list --transfers 4 --checkers 8 --stats 30s --log-level INFO \
                    "$BORG_REPOSITORY" "$RCLONE_REMOTE_PATH"; then
                    if /usr/bin/rclone --config "$RCLONE_CONFIG" check \
                        --one-way --size-only \
                        "$BORG_REPOSITORY" "$RCLONE_REMOTE_PATH"; then
                        OFFSITE_STATUS=1
                    else
                        echo "[ERROR] rclone size verification of the off-site copy failed." >&2
                    fi
                else
                    echo "[ERROR] rclone synchronization to the off-site S3 repository failed." >&2
                fi
            else
                echo "[ERROR] Off-site sync safety check failed; the S3 prefix was not changed." >&2
            fi
        else
            echo "[ERROR] Borgmatic failed; skipping off-site synchronization." >&2
        fi
    fi
fi

LAST_RUN_TIMESTAMP="$(date +%s)"
if (( BORG_STATUS == 0 )); then
    LAST_BORG_SUCCESS="$LAST_RUN_TIMESTAMP"
fi
if (( OFFSITE_ATTEMPTED && OFFSITE_STATUS == 1 )); then
    LAST_OFFSITE_SUCCESS="$LAST_RUN_TIMESTAMP"
fi
if (( BORG_STATUS == 0 && OFFSITE_STATUS == 1 && STACK_RESTORE_STATUS == 1 )); then
    PIPELINE_STATUS=0
    PIPELINE_SUCCESS=1
    LAST_PIPELINE_SUCCESS="$LAST_RUN_TIMESTAMP"
else
    PIPELINE_STATUS=1
    PIPELINE_SUCCESS=0
fi

if ! temporary_file="$(mktemp "${METRICS_FILE}.tmp.XXXXXX")"; then
    echo "[ERROR] Cannot create temporary Prometheus metrics file." >&2
    exit 70
fi

if ! cat > "$temporary_file" <<EOF
# HELP servehub_borgmatic_backup_last_run_success Whether the most recent local Borgmatic backup succeeded.
# TYPE servehub_borgmatic_backup_last_run_success gauge
servehub_borgmatic_backup_last_run_success $([[ "$BORG_STATUS" -eq 0 ]] && printf 1 || printf 0)
# HELP servehub_borgmatic_backup_last_run_timestamp_seconds Unix timestamp of the last local Borg backup attempt.
# TYPE servehub_borgmatic_backup_last_run_timestamp_seconds gauge
servehub_borgmatic_backup_last_run_timestamp_seconds $LAST_RUN_TIMESTAMP
# HELP servehub_borgmatic_backup_last_success_timestamp_seconds Unix timestamp of the last successful local Borg backup.
# TYPE servehub_borgmatic_backup_last_success_timestamp_seconds gauge
servehub_borgmatic_backup_last_success_timestamp_seconds $LAST_BORG_SUCCESS
# HELP servehub_offsite_backup_last_run_success Whether the most recent rclone synchronization and size verification succeeded.
# TYPE servehub_offsite_backup_last_run_success gauge
servehub_offsite_backup_last_run_success $OFFSITE_STATUS
# HELP servehub_offsite_backup_last_attempt_timestamp_seconds Unix timestamp of the most recent actual off-site synchronization attempt.
# TYPE servehub_offsite_backup_last_attempt_timestamp_seconds gauge
servehub_offsite_backup_last_attempt_timestamp_seconds $LAST_OFFSITE_ATTEMPT
# HELP servehub_offsite_backup_last_success_timestamp_seconds Unix timestamp of the most recent successful off-site synchronization and verification.
# TYPE servehub_offsite_backup_last_success_timestamp_seconds gauge
servehub_offsite_backup_last_success_timestamp_seconds $LAST_OFFSITE_SUCCESS
# HELP servehub_backup_stack_restore_success Whether the previously running Compose services were restored after backup.
# TYPE servehub_backup_stack_restore_success gauge
servehub_backup_stack_restore_success $STACK_RESTORE_STATUS
# HELP servehub_backup_pipeline_last_run_success Whether local backup, S3 sync, and Compose restoration all succeeded.
# TYPE servehub_backup_pipeline_last_run_success gauge
servehub_backup_pipeline_last_run_success $PIPELINE_SUCCESS
# HELP servehub_backup_pipeline_last_run_timestamp_seconds Unix timestamp of the most recent full backup pipeline attempt.
# TYPE servehub_backup_pipeline_last_run_timestamp_seconds gauge
servehub_backup_pipeline_last_run_timestamp_seconds $LAST_RUN_TIMESTAMP
# HELP servehub_backup_pipeline_last_success_timestamp_seconds Unix timestamp of the last fully successful backup pipeline.
# TYPE servehub_backup_pipeline_last_success_timestamp_seconds gauge
servehub_backup_pipeline_last_success_timestamp_seconds $LAST_PIPELINE_SUCCESS
EOF
then
    rm -f "$temporary_file"
    echo "[ERROR] Cannot write temporary Prometheus metrics file." >&2
    exit 70
fi

if ! chmod 0644 "$temporary_file" || ! mv -f "$temporary_file" "$METRICS_FILE"; then
    rm -f "$temporary_file"
    echo "[ERROR] Cannot publish Prometheus metrics." >&2
    exit 70
fi
METRICS_PUBLISHED=1

exit "$PIPELINE_STATUS"
