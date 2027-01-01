#!/bin/bash
# Run from a macOS GUI login. All network fixtures are on loopback.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
python=.build-fixtures/bin/python
export MOUNTLY_RCLONE="${MOUNTLY_RCLONE:-$PWD/.build/tools/rclone}"
minio="${MOUNTLY_MINIO:-$PWD/.build/tools/minio}"
for tool in "$python" "$minio" "$MOUNTLY_RCLONE"; do
    [[ -x "$tool" ]] || { echo "Missing executable $tool"; exit 2; }
done
if [[ -z "${MOUNTLY_TEST_WATCH_ACTIVE:-}" ]]; then
    exec "$python" scripts/test_resources.py -- /bin/bash scripts/verify-release.sh "$@"
fi
"$python" scripts/test_resource_watch.py
"$python" scripts/test_idle_report.py
"$python" scripts/test_loopback_server.py
"$python" scripts/test_observe_images.py
xcrun swiftc -typecheck -swift-version 6 -warnings-as-errors scripts/observe_app.swift
"$python" scripts/test_version_lab.py
"$python" -O scripts/test_lab_image.py
xcrun swiftc -typecheck -parse-as-library -swift-version 6 -warnings-as-errors scripts/catalog_control.swift
xcrun swift -swift-version 6 -warnings-as-errors scripts/check_symbols.swift Sources/Mountly/*.swift Sources/FinderExtension/*.swift
git cat-file -e 'd33cda4^{commit}'
unset MOUNTLY_LAB_FILESYSTEM
unset MOUNTLY_DOCKER_PEER MOUNTLY_DOCKER_LATE MOUNTLY_DOCKER_REOPEN MOUNTLY_DOCKER_PREFIX MOUNTLY_DOCKER_PORT
unset MOUNTLY_DOCKER_DOCS MOUNTLY_DOCKER_DISK MOUNTLY_DOCKER_PROVIDER MOUNTLY_DOCKER_PAUSE MOUNTLY_DOCKER_PYTHON
unset MOUNTLY_UNTRUSTED_FTPS MOUNTLY_FTPS_CHECK MOUNTLY_TEST_CA
unset MOUNTLY_HISTORY_LOAD_ROOT MOUNTLY_HISTORY_LOAD_PORT MOUNTLY_HISTORY_LOAD_MODE MOUNTLY_HISTORY_LOAD_BLOCKS
unset MOUNTLY_NATIVE_ROOT MOUNTLY_NATIVE_PORT MOUNTLY_NATIVE_SHARE MOUNTLY_NATIVE_KIND MOUNTLY_NATIVE_MOUNT_PORT MOUNTLY_NATIVE_ACTION
unset MOUNTLY_REVIEW_MOUNTS MOUNTLY_REVIEW_PROGRESS MOUNTLY_REVIEW_COST MOUNTLY_REVIEW_SIBLINGS MOUNTLY_REVIEW_OPTIMIZED
unset MOUNTLY_NAME_RACE MOUNTLY_SPELLING_GATE MOUNTLY_MARKER_VERSIONS
unset MOUNTLY_WRITE_COUNTS MOUNTLY_WRITE_BYTES MOUNTLY_WRITE_PROOFS MOUNTLY_WRITE_DELAY_MS
unset MOUNTLY_S3_COMPLETION MOUNTLY_COMPLETION_PORT MOUNTLY_COMPLETION_ROOT
unset MOUNTLY_COMPLETION_PREFIX MOUNTLY_COMPLETION_CASES
unset MOUNTLY_S3_MOVES MOUNTLY_S3_MOVE_SPACE MOUNTLY_S3_MOVE_PORT MOUNTLY_S3_MOVE_ROOT
unset MOUNTLY_S3_MOVE_ID MOUNTLY_S3_MOVE_CASE MOUNTLY_S3_MOVE_PHASE MOUNTLY_S3_MOVE_PREFIX
unset MOUNTLY_S3_WRITE_GATE MOUNTLY_S3_WRITE_CASES MOUNTLY_DROPBOX_FOLDERS MOUNTLY_DROPBOX_FOLDER_ROOT MOUNTLY_FOLDER_RESTORED
unset MOUNTLY_PROOF_MEMORY MOUNTLY_INSPECT_POOL MOUNTLY_BATCH_RECEIPTS MOUNTLY_REPLAY_PORT
unset MOUNTLY_SHARED_READ_DELAY_MS MOUNTLY_PAIR_COST
unset MOUNTLY_SFTP_RANGES MOUNTLY_SFTP_RANGE_PORT
unset MOUNTLY_XPC_DELAY_MS MOUNTLY_XPC_ROUNDS MOUNTLY_PATH_TEST MOUNTLY_PATH_MOUNT MOUNTLY_PATH_EDIT
unset MOUNTLY_INDICATOR_BUNDLE MOUNTLY_DAV_WRITE_ROOT MOUNTLY_DAV_WRITE_LAB
unset MOUNTLY_DAV_BACKUP_LAB MOUNTLY_DAV_BACKUP_CASES MOUNTLY_DAV_BACKUP_ROOT
unset MOUNTLY_STS_TEST MOUNTLY_STS_ROOT MOUNTLY_STS_PORT MOUNTLY_STS_REOPEN
unset MOUNTLY_CLAIM_FOLDER MOUNTLY_CLAIM_STRESS MOUNTLY_VAULT_S3_PHASE MOUNTLY_S3_VAULT
unset MOUNTLY_VAULT_LATENCY_MS MOUNTLY_VAULT_GROUPS MOUNTLY_VAULT_PARTS MOUNTLY_VAULT_PARTS_STAGE
unset MOUNTLY_OLDER_ORIGIN MOUNTLY_RETURN_DIR MOUNTLY_RETURN_PHASE
unset MOUNTLY_GALLERY_ROOT MOUNTLY_GALLERY_PORT MOUNTLY_GALLERY_COUNT MOUNTLY_GALLERY_SECONDS
unset MOUNTLY_MEDIA_ROOT MOUNTLY_MEDIA_PORT
unset MOUNTLY_FTP_END_TEST MOUNTLY_CREATE_ROUNDS MOUNTLY_FTP_OPEN_TEST MOUNTLY_FTP_STAGE_TEST MOUNTLY_CONTROL_TRIAL
unset MOUNTLY_FTP_REUSE_ROUNDS
unset MOUNTLY_EDITOR_SIGNALS MOUNTLY_EDITOR_SMOKE MOUNTLY_EDITOR_TRIGGER
unset MOUNTLY_MOUNTED_WARNINGS MOUNTLY_WARNING_OPTIMIZED MOUNTLY_WARNING_PORT MOUNTLY_WARNING_FOLDER
unset MOUNTLY_NATIVE_REVALIDATION
unset MOUNTLY_EDITOR_FOCUS MOUNTLY_EDITOR_ROUNDS MOUNTLY_EDITOR_TRACE MOUNTLY_EDITOR_COORDINATED
unset MOUNTLY_BENCH_READ_MIB MOUNTLY_BENCH_DIGEST MOUNTLY_BENCH_S3_PORT MOUNTLY_BENCH_SFTP MOUNTLY_BENCH_SECONDS MOUNTLY_BENCH_OPEN_MS
unset MOUNTLY_BENCH_EDIT MOUNTLY_BENCH_AUTO MOUNTLY_BENCH_LOCAL MOUNTLY_BENCH_OFFLINE MOUNTLY_BENCH_HIDDEN
unset MOUNTLY_BENCH_REQUIRE_RELEASED MOUNTLY_BENCH_REQUIRE_QUIET MOUNTLY_BENCH_TAG MOUNTLY_BENCH_COUNTS
unset MOUNTLY_BENCH_PRESSURE MOUNTLY_BENCH_CYCLES MOUNTLY_BENCH_WARMUP MOUNTLY_BENCH_LAST_SECONDS MOUNTLY_BENCH_WINDOWS
unset MOUNTLY_RULE_CAPTIONS
unset MOUNTLY_POWER_PHASE MOUNTLY_POWER_ROOT MOUNTLY_POWER_PROFILE
unset MOUNTLY_UPDATE_LAB MOUNTLY_UPDATE_VERSION MOUNTLY_RELEASE_FEED
unset MOUNTLY_FORMAT_UPGRADE MOUNTLY_UPGRADE_TEST MOUNTLY_LEGACY_EDIT_SMOKE
unset MOUNTLY_EXPAND_TEST MOUNTLY_EXPAND_ROOT MOUNTLY_EXPAND_ID MOUNTLY_EXPAND_PHASE
unset MOUNTLY_DRAG_ROOT MOUNTLY_DRAG_PORT
unset MOUNTLY_MAC_FILE_TEST MOUNTLY_MAC_FILE_ROOT MOUNTLY_TRASH_TEST MOUNTLY_TRASH_POINTS MOUNTLY_TRASH_DAV
unset MOUNTLY_COLD_FOLDER MOUNTLY_COLD_WAITS MOUNTLY_COLD_READERS
unset MOUNTLY_COLD_NESTED MOUNTLY_COLD_API MOUNTLY_COLD_REPEATS
unset MOUNTLY_PROMISE_WINDOW MOUNTLY_HFS_CLOCK MOUNTLY_NATIVE_EDIT MOUNTLY_PARALLEL_EDIT MOUNTLY_PARALLEL_ROUNDS MOUNTLY_GROW_EDIT
unset MOUNTLY_LIST_LAB MOUNTLY_LIST_COUNT MOUNTLY_LIST_MOUNT MOUNTLY_LIST_REPEAT
unset MOUNTLY_LIST_CATALOG MOUNTLY_LIST_FAULTS MOUNTLY_LIST_FALLBACK MOUNTLY_LIST_COLD MOUNTLY_LIST_SCRATCH MOUNTLY_LIST_CHANGED MOUNTLY_LIST_IDLE
unset MOUNTLY_PACKED_PORT MOUNTLY_PACKED_COUNT MOUNTLY_PACKED_MODE MOUNTLY_PACKED_MOUNT
unset MOUNTLY_PACKED_SSD MOUNTLY_PACKED_IDLE MOUNTLY_PACKED_FLAT
unset MOUNTLY_CATALOG_FIRST MOUNTLY_CATALOG_KIND MOUNTLY_CATALOG_PORT MOUNTLY_CATALOG_SHORT MOUNTLY_CATALOG_MOUNT MOUNTLY_CATALOG_COUNT
unset MOUNTLY_CLOUD_ATTEMPT_RESTART MOUNTLY_CLOUD_ATTEMPT_SERVICE MOUNTLY_CLOUD_ATTEMPT_STAGE
unset MOUNTLY_CLOUD_ATTEMPT_PORT MOUNTLY_CLOUD_ATTEMPT_CONNECTION MOUNTLY_CLOUD_ATTEMPT_ROOT MOUNTLY_CLOUD_ATTEMPT_FULL_VOLUME
unset MOUNTLY_GOOGLE_COPY_FIXTURE MOUNTLY_GOOGLE_COPY_UI MOUNTLY_GOOGLE_COST_MIB MOUNTLY_GOOGLE_SIGNALS
unset MOUNTLY_ONEDRIVE_COPY_FIXTURE MOUNTLY_ONEDRIVE_REVIEW MOUNTLY_ONEDRIVE_COST_MIB MOUNTLY_ONEDRIVE_SIGNALS MOUNTLY_ONEDRIVE_COPY_UI
unset MOUNTLY_DROPBOX_FIXTURE MOUNTLY_DROPBOX_COPY_FIXTURE MOUNTLY_DROPBOX_COPY_UI MOUNTLY_DROPBOX_COPY_MIB MOUNTLY_DROPBOX_SESSIONS
unset MOUNTLY_CLOUD_INTERRUPTS MOUNTLY_CRYPT_FIXTURE MOUNTLY_CRYPT_WIDE MOUNTLY_CRYPT_MOUNT MOUNTLY_CRYPT_WINDOW MOUNTLY_CRYPT_METHOD MOUNTLY_VAULT_FIXTURE MOUNTLY_VAULT_COLLECTION MOUNTLY_VAULT_COST MOUNTLY_LAB_FAULTS
unset MOUNTLY_BATCH_LAB MOUNTLY_BATCH_ID MOUNTLY_BATCH_PORT MOUNTLY_BATCH_ACTION
unset MOUNTLY_COPY_VOLUME MOUNTLY_COPY_VOLUME_PHASE MOUNTLY_COPY_VOLUME_ID
unset MOUNTLY_COPY_RESTART MOUNTLY_COPY_PHASE
unset MOUNTLY_RESERVATION_SCALE
unset MOUNTLY_FINDER_LIST_COST MOUNTLY_FINDER_LIST_ROUNDS MOUNTLY_FINDER_LIST_REUSE
unset MOUNTLY_COUNT_TEST MOUNTLY_ADMISSION_COST MOUNTLY_PAGE_COST MOUNTLY_HISTORY_COST MOUNTLY_HISTORY_REFERENCE
unset MOUNTLY_FINDER_PENDING_COST MOUNTLY_FINDER_PENDING_REFERENCE
unset MOUNTLY_LOOKUP_COST MOUNTLY_LOOKUP_RELEASE MOUNTLY_PANEL_QUEUE MOUNTLY_PANEL_MOUNT
unset MOUNTLY_VERSION_RETIRE MOUNTLY_VERSION_RACES
unset MOUNTLY_RESPONSIVE MOUNTLY_RESPONSIVE_RESET MOUNTLY_RESPONSIVE_MOUNT
unset MOUNTLY_PREPARE_RESET MOUNTLY_EXPLORER_UI MOUNTLY_EXPLORER_PORT
unset MOUNTLY_BATCH_RESTART MOUNTLY_BATCH_DIR MOUNTLY_BATCH_PROFILE MOUNTLY_BATCH_PHASE MOUNTLY_BATCH_SCALE
unset MOUNTLY_LARGE_FAILURE MOUNTLY_LARGE_LENGTH MOUNTLY_LARGE_FAULTS MOUNTLY_LARGE_VOLUMES MOUNTLY_LARGE_PRESSURE
unset MOUNTLY_TRACE_DISK MOUNTLY_LARGE_CATALOG MOUNTLY_LARGE_ROOT MOUNTLY_LARGE_PORT MOUNTLY_LARGE_MODE MOUNTLY_LARGE_AHEAD
unset MOUNTLY_JOURNAL_PRESSURE MOUNTLY_JOURNAL_ROOT MOUNTLY_JOURNAL_MIB MOUNTLY_RECEIVER_UI
unset MOUNTLY_ORIGINAL_RESTART MOUNTLY_ORIGINAL_STEP MOUNTLY_LOCAL_ORIGINAL_FILES MOUNTLY_STORED_REPEAT
unset MOUNTLY_ORIGINAL_MIB MOUNTLY_SNAPSHOT_MIB MOUNTLY_PARTIAL_MIB MOUNTLY_BLOCK_TRIAL MOUNTLY_CACHE_UI MOUNTLY_CACHE_LAB MOUNTLY_PREVIEW_UI
unset MOUNTLY_ROUNDTRIP_ROOT MOUNTLY_FINDER_ROUNDTRIP MOUNTLY_FINDER_NATIVE
unset MOUNTLY_GESTURE_BUSY MOUNTLY_GESTURE_CONTROL MOUNTLY_GESTURE_EXTRA MOUNTLY_GESTURE_SOURCE MOUNTLY_GESTURE_TRACE
unset MOUNTLY_FINDER_TAGGED_READS MOUNTLY_FINDER_TAGGED_PAIR
unset MOUNTLY_FINDER_BULK_READ MOUNTLY_FINDER_DELAY MOUNTLY_FINDER_GUARD MOUNTLY_FINDER_DAV_QUOTED MOUNTLY_FINDER_UNOPENED MOUNTLY_FINDER_S3_UNVERSIONED MOUNTLY_BRIDGE_READ_COST MOUNTLY_BRIDGE_PEER_COST MOUNTLY_BRIDGE_PEER_QUIET MOUNTLY_BRIDGE_PEER_REUSE
unset MOUNTLY_ACCESS_LAB MOUNTLY_FINDER_LAB MOUNTLY_FINDER_DIRECTORY MOUNTLY_EXTENDED_DISK
unset MOUNTLY_COPY_SERVER MOUNTLY_COPY_SCENARIOS MOUNTLY_COPY_KIND MOUNTLY_COPY_KIB MOUNTLY_COPY_HASH
unset MOUNTLY_BUCKET_COPY_TEST MOUNTLY_MINIO MOUNTLY_S3_SERVER MOUNTLY_SYNC_ONLY MOUNTLY_MANAGER_TEST
unset MOUNTLY_PARTS_TEST MOUNTLY_ARCHIVE_TEST MOUNTLY_CLASS_TEST MOUNTLY_CLASS_UNAVAILABLE MOUNTLY_PROGRESS_TEST MOUNTLY_BACKUP_TEST MOUNTLY_LIMIT_TEST MOUNTLY_VERSIONS MOUNTLY_LAB_STEPS MOUNTLY_LAB_PLAN MOUNTLY_METADATA MOUNTLY_EXPLORER MOUNTLY_INTEGRITY_ONLY
unset MOUNTLY_LAB_PREFIX MOUNTLY_LAB_DUPLICATE
unset MOUNTLY_RESUME_UI MOUNTLY_STORED_AUDIT_TEST MOUNTLY_DIRECTORY_TEST MOUNTLY_PENDING_TEST MOUNTLY_PENDING_IDLE MOUNTLY_PROFILE_TEST MOUNTLY_RULES_TEST MOUNTLY_LAB_PAIR MOUNTLY_LAB_ROLE MOUNTLY_INDEX_TEST MOUNTLY_CRASH_WRITES MOUNTLY_CRASH_DIR MOUNTLY_REOPEN_STATE MOUNTLY_TWO_MACS MOUNTLY_PEER MOUNTLY_EDIT_SMOKE MOUNTLY_AUTO_SMOKE MOUNTLY_DRAFT_HISTORY_TEST MOUNTLY_WRITE_DISK_TEST
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
unset MOUNTLY_SSH_ROTATION MOUNTLY_SSH_PORT MOUNTLY_SSH_ORIGINAL MOUNTLY_SSH_REPLACEMENT
unset MOUNTLY_DAV_PROBE_PORT MOUNTLY_DAV_PROBE_COUNT MOUNTLY_DAV_PROBE_SIGNAL
unset MOUNTLY_THREAD_SANITIZER MOUNTLY_EDITOR_SERVERS MOUNTLY_CONNECTION_EDITOR MOUNTLY_S3_PROBE_PORT MOUNTLY_S3_PROBE_COUNT MOUNTLY_S3_CANCEL_SIGNAL
unset MOUNTLY_DAV_LOCK_SERVER MOUNTLY_DAV_LOCK_ROOT
unset MOUNTLY_DAV_DUPLICATE_ROOT MOUNTLY_DAV_DUPLICATE_ID MOUNTLY_DAV_DUPLICATE_PORT
unset MOUNTLY_DAV_DUPLICATE_REOPEN MOUNTLY_DAV_DUPLICATE_UI
unset MOUNTLY_DAV_RENAME_PORT MOUNTLY_DAV_RENAME_ROOT MOUNTLY_DAV_RENAME_ID
unset MOUNTLY_DAV_RENAME_FOLLOW MOUNTLY_DAV_RENAME_REOPEN MOUNTLY_DAV_RENAME_STOP MOUNTLY_RENAME_UI_PORT
unset MOUNTLY_BATCH_FOREGROUND MOUNTLY_NAME_BARRIER MOUNTLY_NAME_BARRIER_PORT MOUNTLY_BATCH_NAMES_COUNT
unset MOUNTLY_S3_DUPLICATES MOUNTLY_DUPLICATE_ID MOUNTLY_DUPLICATE_SCENARIO
unset MOUNTLY_S3_RENAMES MOUNTLY_S3_RENAME_UI MOUNTLY_RENAMES_ID MOUNTLY_RENAMES_PORT
unset MOUNTLY_RENAMES_PREFIX MOUNTLY_RENAMES_MODE MOUNTLY_RENAMES_ROOT MOUNTLY_RENAMES_REOPEN
unset MOUNTLY_S3_DESTINATIONS MOUNTLY_BATCH_FOLDER_UI MOUNTLY_DEST_PORT MOUNTLY_DEST_ID
unset MOUNTLY_DEST_BASE MOUNTLY_DEST_REOPEN MOUNTLY_DEST_PREFIX
unset MOUNTLY_DUPLICATE_UI MOUNTLY_DUPLICATE_UI_PREFIX
unset MOUNTLY_OFFLINE_VERSIONS MOUNTLY_OFFLINE_SCALE MOUNTLY_DROP_SELECTION
unset MOUNTLY_PRELOAD_PORT MOUNTLY_PRELOAD_S3 MOUNTLY_PRELOAD_INCOMING
unset MOUNTLY_BRIDGE_VERSION_TEST MOUNTLY_BRIDGE_TEST_ROOT
unset MOUNTLY_EJECTION_EVENTS MOUNTLY_MOUNT_OUTCOMES MOUNTLY_EDIT_OUTCOME
echo "Unit and recovery"
swift test
# Exercise the real FSEvents barrier separately from the CPU-heavy suite.
LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 MOUNTLY_EJECTION_EVENTS=1 swift test --skip-build \
  --filter 'ejectionCheckRefusesADraftDuringEventDelivery|draftPresentation'
MOUNTLY_RESERVATION_SCALE=1 swift test --skip-build --filter finderReservationFullDirectoryMap
MOUNTLY_DROPBOX_MOUNTED=1 "$python" scripts/dropbox_lab.py --skip-build
"$python" scripts/dropbox_copy_lab.py --skip-build
"$python" scripts/dropbox_copy_lab.py --skip-build --sessions
"$python" scripts/dropbox_folders.py --skip-build
"$python" scripts/dropbox_copy_lab.py --skip-build --mib 151
"$python" scripts/cloud_copy_parallel.py --skip-build --service dropbox --mib 151 --pair
"$python" scripts/onedrive_copy_lab.py --skip-build
"$python" scripts/onedrive_copy_lab.py --skip-build --mib 64
"$python" scripts/google_drive_copy_lab.py --skip-build
"$python" scripts/google_drive_copy_lab.py --skip-build --mib 64
"$python" scripts/cloud_copy_parallel.py --skip-build
"$python" scripts/cloud_copy_parallel.py --skip-build --pair --mib 128
"$python" scripts/cloud_copy_restart.py --skip-build --full-volume
"$python" scripts/s3_connection.py --skip-build
"$python" scripts/dav_connection.py --skip-build
echo "Conditional Finder reads, writers and interrupted replacements"
MOUNTLY_BRIDGE_VERSION_TEST=1 MOUNTLY_MINIO="$minio" "$python" scripts/fixtures.py
echo "Memory during installation, digest verification and reads of one large original"
MOUNTLY_ORIGINAL_MIB=128 swift test --skip-build --no-parallel --filter boundedOriginalMemory
MOUNTLY_LOCAL_CHECK_MIB=128 swift test --skip-build --no-parallel --filter boundedLocalCloudCheck
MOUNTLY_LOCAL_ORIGINAL_FILES=2048 swift test --skip-build --no-parallel --filter offlineOriginalManyFiles
"$python" scripts/original_restart.py
echo "Selected local files, then an offline review with a second client"
MOUNTLY_DROP_SELECTION=1 MOUNTLY_MINIO="$minio" "$python" scripts/fixtures.py
MOUNTLY_OFFLINE_SCALE=1 swift test --skip-build --no-parallel --filter 'oneOfflinePlanInLargeIndex|offlineContentOneSelectionInLargeFolder|offlineListsInLargeIndex|offlineBatchLargeSelection|offlineSparseEstimateAtScale|ejectedOriginalsLargeIndex'
MOUNTLY_OFFLINE_VERSIONS=1 MOUNTLY_MINIO="$minio" "$python" scripts/fixtures.py
echo "Connection editor with all direct protocols over loopback"
MOUNTLY_EDITOR_SERVERS=1 "$python" scripts/fixtures.py
MOUNTLY_EDITOR_SERVERS=1 MOUNTLY_MINIO="$minio" "$python" scripts/fixtures.py
MOUNTLY_EDITOR_SERVERS=1 MOUNTLY_S3_SERVER="$MOUNTLY_RCLONE" "$python" scripts/fixtures.py
LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 MOUNTLY_INSPECT_POOL=1 swift test --skip-build \
    --filter localCopyInspectionDeliversWhileCooperativePoolIsBusy
LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 MOUNTLY_INSPECT_POOL=1 swift test --skip-build \
    --filter cloudSelectionDeliversWhileCooperativePoolIsBusy
LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 MOUNTLY_INSPECT_POOL=1 swift test --skip-build \
    --filter loopbackClientAndServerProgressWithBusyWorker
MOUNTLY_MOUNT_OUTCOMES=1 swift test --skip-build --filter mountHelperConfirmsLostReplies
LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 swift test --skip-build \
  --filter 'pairedTailUsesOnlyTheReservedAllowance|helperQuery|abortWhenBackpressured|streamSplitsUnevenCallbacks|metadataPaddingIsIndependentOfRemoteObjects'
echo "On-demand disk image and WebDAV under cooperative pool pressure"
LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 MOUNTLY_MOUNT_TEST=1 MOUNTLY_LOCAL_TEST=1 MOUNTLY_VERIFY_IMAGE=1 \
  swift test --skip-build --filter '^(.*\.)?(mountedVolume|verifyImage|localDisk)\('
MOUNTLY_XPC_ROUNDS=32 MOUNTLY_XPC_DELAY_MS=6200 swift test --skip-build --filter finderRoundTripsThroughAnonymousXPC
xcrun swiftc -O -whole-module-optimization -parse-as-library -package-name Mountly -swift-version 6 \
    Sources/BadgeKit/*.swift scripts/finder_load.swift -o "$scratch/finder-load"
"$scratch/finder-load"
"$python" scripts/claim_test.py
scripts/recovery.sh
"$python" scripts/power_cut.py
"$python" scripts/finder_space.py
"$python" scripts/finder_space.py --mib 512
MOUNTLY_SNAPSHOT_MIB=32 swift test --skip-build --filter snapshotResources
MOUNTLY_PARTIAL_MIB=32 swift test --skip-build --filter checkpointWriterResources
echo "Paired copies with startup skew, tail delays, cancellation and range recovery"
MOUNTLY_SHARED_READ_DELAY_MS=135 MOUNTLY_MINIO="$minio" "$python" scripts/fixtures.py
MOUNTLY_PAIR_PACED=1 MOUNTLY_MINIO="$minio" "$python" scripts/fixtures.py
LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 "$python" scripts/sftp_ranges.py --skip-build
echo "Change SFTP host key after reviewing local edits, reopen offline, restore server"
"$python" scripts/sftp_rotation.py --skip-build
"$python" scripts/copy_stream_lab.py --debug --skip-build
LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 "$python" scripts/copy_stream_lab.py --debug --skip-build --mib 8 --modes worker interface
"$python" scripts/copy_stream_lab.py --debug --skip-build --mib 16 --modes pressure cancel split busy changed refused cut paused stopped
"$python" scripts/copy_stream_lab.py --debug --skip-build --protocols dav --modes reused
echo "FTP complete reads and session reuse"
MOUNTLY_FTP_END_TEST=80 "$python" scripts/fixtures.py
MOUNTLY_FTP_OPEN_TEST=1 "$python" scripts/fixtures.py
"$python" scripts/ftps_control_lab.py --skip-build
MOUNTLY_FTP_STAGE_TEST=1 "$python" scripts/fixtures.py
MOUNTLY_FTP_REUSE_ROUNDS=8 "$python" scripts/fixtures.py
MOUNTLY_MINIO="$minio" MOUNTLY_EDITOR_SIGNALS=1 "$python" scripts/fixtures.py
MOUNTLY_PATH_TEST=1 MOUNTLY_PATH_MOUNT=1 MOUNTLY_PATH_EDIT=1 MOUNTLY_MINIO="$minio" "$python" scripts/fixtures.py
MOUNTLY_NAME_RACE=1 MOUNTLY_MINIO="$minio" "$python" scripts/fixtures.py
MOUNTLY_NAME_RACE=copy MOUNTLY_MINIO="$minio" "$python" scripts/fixtures.py
MOUNTLY_NAME_RACE=folder MOUNTLY_MINIO="$minio" "$python" scripts/fixtures.py
MOUNTLY_NAME_RACE=delivery MOUNTLY_MINIO="$minio" "$python" scripts/fixtures.py
MOUNTLY_NAME_RACE=delivery MOUNTLY_MARKER_VERSIONS=1 MOUNTLY_MINIO="" MOUNTLY_S3_SERVER="" "$python" scripts/fixtures.py
"$python" scripts/s3_write_readback.py --skip-build
echo "Race final multipart publication and interrupt part or completion responses"
MOUNTLY_MINIO="$minio" MOUNTLY_S3_COMPLETION=1 "$python" scripts/fixtures.py
echo "Check S3 moves against another client, lost acknowledgments, restart and insufficient space"
MOUNTLY_MINIO="$minio" MOUNTLY_S3_MOVES=1 "$python" scripts/fixtures.py
for format in APFS HFS+; do
    MOUNTLY_LAB_FILESYSTEM="$format" MOUNTLY_S3_MOVE_SPACE=1 MOUNTLY_MINIO="$minio" MOUNTLY_S3_MOVES=1 \
        "$python" scripts/fixtures.py
done
MOUNTLY_WRITE_COUNTS=1 MOUNTLY_MINIO="$minio" "$python" scripts/fixtures.py
MOUNTLY_WRITE_COUNTS=1 MOUNTLY_WRITE_BYTES=12583043 MOUNTLY_MINIO="$minio" "$python" scripts/fixtures.py
"$python" scripts/publication_replay.py --skip-build
MOUNTLY_WRITE_PROOFS=1 MOUNTLY_MINIO="$minio" "$python" scripts/fixtures.py
MOUNTLY_PROOF_MEMORY=1 MOUNTLY_MINIO="$minio" "$python" scripts/fixtures.py
MOUNTLY_CREATE_ROUNDS=8 MOUNTLY_MINIO="$minio" "$python" scripts/fixtures.py
"$python" scripts/large_copy.py
echo "Foreground reads during S3 version recovery, pause and failed ranges"
"$python" scripts/history_load.py --skip-build --blocks 8 --mib-s 0 --delay-ms 25 \
    --mode priority --mode limited --mode compact --mode reset --mode cancel --mode pause
"$python" scripts/history_load.py --skip-build --blocks 8 --mib-s 0 --delay-ms 25 \
    --after 2 --mode pause --mode changed --mode cut
"$python" scripts/large_copy.py --bursts --faults --ahead 0 --delay-ms 24
"$python" scripts/large_copy.py --bursts --volumes 8 --bytes 16777216 --delay-ms 10 --ahead 0 --skip-build
"$python" scripts/large_copy.py --bursts --volumes 8 --bytes 16777216 --delay-ms 10 --ahead 0 --pressure critical --skip-build
"$python" scripts/finder_failures.py full --probe --skip-build
"$python" scripts/finder_failures.py changed --probe --skip-build
"$python" scripts/finder_failures.py move --probe --skip-build
"$python" scripts/large_copy.py --mounted --ahead 0 --catalog --delay-ms 10
if command -v ffmpeg >/dev/null && ffmpeg -hide_banner -encoders 2>/dev/null | grep ' libx264 ' >/dev/null; then
    echo "AVPlayer, Quick Look, seeking and cancelled media requests"
    "$python" scripts/media_lab.py --ahead 0 --delay-ms 10
else
    echo "SKIP synthetic video needs ffmpeg with libx264"
fi
scripts/capacity.sh
"$python" scripts/lifecycle.py
echo "Interrupted listings, partial responses and verified copies after reconnection"
"$python" scripts/listing_failures.py --skip-build --session-reads --delay-ms 40
"$python" scripts/listing_failures.py --skip-build --mount --delay-ms 80
"$python" scripts/listing_failures.py --skip-build --mount --catalog --changed --interrupt --cold --item-faults --count 20053 --delay-ms 40
"$python" scripts/listing_failures.py --skip-build --mount --catalog --changed --cold --fallback --count 8065 --delay-ms 10
MOUNTLY_COLD_FOLDER=100000 MOUNTLY_COLD_WAITS=0,500,0 swift test --skip-build --filter coldLocalDirectory
for folder in 2048 100000; do
  MOUNTLY_COLD_FOLDER="$folder" MOUNTLY_COLD_NESTED=1 MOUNTLY_COLD_READERS=6 \
    MOUNTLY_COLD_API=mixed MOUNTLY_COLD_REPEATS=10 swift test --skip-build --filter coldLocalDirectory
done
echo "Optimized FTP and WebDAV catalogs with bounded local indexes"
"$python" scripts/catalog_lab.py --mount --delay-ms 80 --repeat 3
"$python" scripts/catalog_lab.py --short --delay-ms 80 --skip-build
for kind in FTP SFTP; do
    "$python" scripts/catalog_lab.py --kind "$kind" --count 30000 --vary-dates --skip-build
done
echo "S3 disk-backed catalogs, grouped names, selections and version changes"
"$python" scripts/large_catalog.py --skip-build --mount --count 20053 --distinct-dates --ssd
"$python" scripts/large_catalog.py --skip-build --mount --count 20053 --flat
"$python" scripts/large_catalog.py --skip-build --tree
"$python" scripts/large_catalog.py --skip-build --faults
echo "Saved HFSX and legacy exFAT maps, expansion, metadata and simultaneous edits"
MOUNTLY_HFS_CLOCK=1 MOUNTLY_NATIVE_EDIT=1 swift test --skip-build --no-parallel \
  --filter 'hfsMountedDatesMatchTheOfflinePreview|expandPrivateEditableImages|mountedEditRequiresIndependentFileAndRealParents'
MOUNTLY_UPGRADE_TEST=1 swift test --skip-build --no-parallel --filter mirrorLegacyDiskOntoANewFilesystem
MOUNTLY_GROW_EDIT=4096 swift test --skip-build --filter pasteLargeFolderOnEmptyEditableDisk
MOUNTLY_PARALLEL_EDIT=100000 MOUNTLY_PARALLEL_ROUNDS=6 swift test --skip-build --filter parallelEditableDirectory
echo "Concurrent edit review, cancellation and stale drafts"
"$python" scripts/large_catalog.py --configuration debug --skip-build --mount --edit-search --count 2048
"$python" scripts/large_catalog.py --configuration debug --skip-build --mount --edit-search --count 2048 --distinct-dates
echo "Offline edit search after the S3 origin shuts down"
"$python" scripts/large_catalog.py --skip-build --mount --edit-search --count 100000
echo "Release build"
scripts/build.sh
MOUNTLY_INDICATOR_BUNDLE="$PWD/dist/.build.noindex/Mountly.app" swift test --filter 'finderIndicatorPackageHasMatchingPairedExecutables|packagedRcloneMatchesBuildOption'
if [[ -n "${MOUNTLY_RCLONE_ARCHIVE:-}" ]]; then
    export MOUNTLY_RCLONE="$PWD/dist/.build.noindex/Mountly.app/Contents/Helpers/rclone"
    codesign --verify --strict "$MOUNTLY_RCLONE"
fi
scripts/dmg.sh
info=dist/.build.noindex/Mountly.app/Contents/Info.plist
version=$(plutil -extract CFBundleShortVersionString raw "$info")
channel=$(plutil -extract MountlyChannel raw "$info" 2>/dev/null || true)
if [[ -n "$channel" ]]; then version="$version-$channel"; fi
(cd dist && shasum -a 256 -c "Mountly-$version-$(uname -m).dmg.sha256")
[[ "$(plutil -extract LSUIElement raw "$info")" == true ]]
[[ "$(plutil -extract CFBundleURLTypes.0.CFBundleURLSchemes.0 raw "$info")" == "msauth.$(plutil -extract CFBundleIdentifier raw "$info")" ]]
[[ "$(plutil -extract NSServices.0.NSMessage raw "$info")" == mountlySelection ]]
[[ "$(plutil -extract NSServices.0.NSRequiredContext.NSApplicationIdentifier raw "$info")" == com.apple.finder ]]
for lang in pt-BR en; do
    plutil -lint "dist/.build.noindex/Mountly.app/Contents/Resources/$lang.lproj/ServicesMenu.strings"
done
codesign --verify --deep --strict dist/.build.noindex/Mountly.app
MOUNTLY_INSTALL_DIRECTORY="$scratch/Applications" MOUNTLY_NO_OPEN=1 scripts/install.sh
MOUNTLY_INSTALL_DIRECTORY="$scratch/Applications" MOUNTLY_NO_OPEN=1 scripts/install.sh --replace
[[ "$(ls -A "$scratch/Applications")" == Mountly.app ]]
cmp "$scratch/Applications/Mountly.app/Contents/MacOS/Mountly" dist/.build.noindex/Mountly.app/Contents/MacOS/Mountly
unzip -tq dist/Mountly.zip
ditto -x -k dist/Mountly.zip "$scratch/unzip"
codesign --verify --deep --strict "$scratch/unzip/Mountly.app"
"$python" scripts/verify_indicators.py "$scratch/unzip/Mountly.app"
cmp "$scratch/unzip/Mountly.app/Contents/MacOS/Mountly" dist/.build.noindex/Mountly.app/Contents/MacOS/Mountly
echo "PASS clean install and archive"
"$python" scripts/update_lab.py
echo "Read through hidden disks and release idle S3 and SFTP sessions"
(
    export MOUNTLY_BENCH_COUNTS=1 MOUNTLY_BENCH_CYCLES=1 MOUNTLY_BENCH_LOCAL=1 MOUNTLY_BENCH_HIDDEN=1
    export MOUNTLY_BENCH_READ_MIB=64 MOUNTLY_BENCH_WARMUP=35 MOUNTLY_BENCH_OFFLINE_CHECK=1
    export MOUNTLY_BENCH_REQUIRE_QUIET=1 MOUNTLY_BENCH_REQUIRE_RELEASED=1
    for lab in idle_s3 network_benchmark; do
        report="$scratch/$lab.log"
        if ! MOUNTLY_BENCH_TAG="Release_$lab" "$python" "scripts/$lab.py" 8 >"$report" 2>&1; then
            tail -n 30 "$report" >&2
            exit 1
        fi
        grep -E '^(LOAD |(SSH|S3)_(READ|IDLE|TOTAL) )' "$report"
        "$python" scripts/idle_report.py "$report" --released --cycles 1 --volumes 1 --final-seconds 8 --json
    done
)
echo "Read-only rclone crypt, mounted disk and independent export"
"$python" scripts/crypt_fixture.py --mount
"$python" scripts/crypt_fixture.py --mount --wide --skip-build
"$python" scripts/crypt_fixture.py --mount --method reader --mib 16 --skip-build
"$python" scripts/crypt_fixture.py --mount --method offline --skip-build
echo "Local vault creation, conflict handling and independent restore"
"$python" scripts/vault_fixture.py --skip-build
"$python" scripts/vault_collection.py --skip-build
echo "Verified vault publication, lost responses, restart and competing S3 client"
MOUNTLY_MINIO="$minio" MOUNTLY_S3_VAULT=1 "$python" scripts/fixtures.py
MOUNTLY_VAULT_GROUPS=16 MOUNTLY_MINIO="$minio" MOUNTLY_S3_VAULT=1 "$python" scripts/fixtures.py
MOUNTLY_VAULT_PARTS=1 MOUNTLY_MINIO="$minio" "$python" scripts/fixtures.py
echo "Interrupted cloud requests release the directory queue"
"$python" scripts/cloud_interrupt.py --skip-build
"$python" scripts/rclone_write_lab.py
echo "Native NFS mount, connection loss and independent server read"
"$python" scripts/native_shares.py --kind nfs
if [[ -x "${MOUNTLY_SMB_SERVER:-$PWD/.build/tools/portable-smb-server}" ]]; then
    echo "Native SMB guest mount without stored credentials"
    "$python" scripts/native_shares.py --kind smb
else
    echo "SKIP optional native SMB lab (set MOUNTLY_SMB_SERVER)"
fi
echo "Reviewed S3 uploads with concurrent case-sensitive keys"
MOUNTLY_MINIO="" MOUNTLY_S3_SERVER="" MOUNTLY_EXPLORER=1 "$python" scripts/fixtures.py
echo "Finder spelling, directory search and page boundaries on SFTP"
MOUNTLY_MINIO="$minio" MOUNTLY_PATH_MOUNT=1 MOUNTLY_FINDER_ROUNDTRIP=spellings "$python" scripts/fixtures.py
echo "Finder gesture controls without keyboard, clipboard or visible windows"
for scenario in selection duplicate conflicts same-folder outbound retry move-errors source-outage source-resume browse; do
    MOUNTLY_MINIO="$minio" MOUNTLY_FINDER_ROUNDTRIP=gestures MOUNTLY_FINDER_GUARD=1 \
        MOUNTLY_GESTURE_CONTROL=1 MOUNTLY_GESTURE_BUSY=1 MOUNTLY_GESTURE_EXTRA="$scenario" \
        "$python" scripts/fixtures.py
done
echo "Protocols, disk images, Finder and Quick Look"
for operation in visibility race companions conflict flush move-failure copy sequential metadata return rename actions occupied interrupted-copy \
    archive archive-suffix attachments editor editor-race document document-empty document-race document-interrupt document-tags document-tag-conflict continuation package package-race; do
  echo "Finder $operation across the six direct providers"
  MOUNTLY_MINIO="$minio" MOUNTLY_FINDER_ROUNDTRIP="$operation" "$python" scripts/fixtures.py
done
MOUNTLY_MINIO="$minio" MOUNTLY_FINDER_ROUNDTRIP=race MOUNTLY_FINDER_GUARD=1 "$python" scripts/fixtures.py
for operation in archive attachments editor editor-race document document-empty document-race document-interrupt document-tags document-tag-conflict continuation package package-race; do
    bulk=""
    if [[ "$operation" == document ]]; then bulk=all; fi
    paired=0
    reads=1
    if [[ "$operation" == document-tags ]]; then paired=1; reads=8; fi
    MOUNTLY_FINDER_TAGGED_PAIR="$paired" MOUNTLY_FINDER_TAGGED_READS="$reads" \
    MOUNTLY_FINDER_BULK_READ="$bulk" MOUNTLY_MINIO="$minio" MOUNTLY_FINDER_ROUNDTRIP="$operation" MOUNTLY_FINDER_GUARD=1 \
        MOUNTLY_FINDER_DAV_QUOTED=1 "$python" scripts/fixtures.py
done
MOUNTLY_REVIEW_COST=6 MOUNTLY_REVIEW_SIBLINGS=1000 MOUNTLY_MINIO="$minio" "$python" scripts/fixtures.py
export MOUNTLY_WRITE_DISK_TEST=1
MOUNTLY_REVIEW_MOUNTS=4 MOUNTLY_MINIO="$minio" "$python" scripts/fixtures.py
MOUNTLY_EDIT_OUTCOME=1 MOUNTLY_FTPS_CHECK=1 MOUNTLY_CLAIM_STRESS=12 MOUNTLY_BUCKET_COPY_TEST=1 MOUNTLY_INDEX_TEST=1 MOUNTLY_MINIO="$minio" MOUNTLY_EXPLORER=1 MOUNTLY_METADATA=1 MOUNTLY_VERSIONS=1 MOUNTLY_VERIFY_IMAGE=1 MOUNTLY_LOCAL_TEST=1 \
    MOUNTLY_QUICKLOOK_TEST=1 MOUNTLY_MOUNT_TEST=1 "$python" scripts/fixtures.py
echo "WebDAV repeated ETag, network write and exact verification traffic"
"$python" scripts/dav_backup_lab.py
"$python" scripts/dav_lock_lab.py
"$python" scripts/dav_rename_lab.py --skip-build
"$python" scripts/dav_duplicate_lab.py --skip-build
"$python" scripts/batch_cancel.py
MOUNTLY_MINIO="$minio" MOUNTLY_S3_DUPLICATES=1 "$python" scripts/fixtures.py
echo "Check versioned S3 renames with concurrent updates, lost replies and process restarts"
MOUNTLY_MINIO="$minio" MOUNTLY_S3_RENAMES=1 "$python" scripts/fixtures.py
echo "Verify batch copies to another folder, final conflicts and selected continuations"
"$python" scripts/batch_destinations.py
MOUNTLY_MINIO="$minio" MOUNTLY_S3_DESTINATIONS=1 "$python" scripts/fixtures.py
"$python" scripts/dav_write_lab.py --neighbors 512
"$python" scripts/dav_write_lab.py --large
echo "Native Mac metadata and recoverable Finder deletions"
MOUNTLY_MINIO="$minio" MOUNTLY_MAC_FILE_TEST=1 "$python" scripts/fixtures.py
MOUNTLY_MINIO="$minio" MOUNTLY_TRASH_TEST=1 "$python" scripts/fixtures.py
for scenario in copy move delete race same lost down stale reused resume seek parallel; do
    "$python" scripts/finder_network_drag.py "$scenario" --probe --skip-build
done
"$python" scripts/finder_network_drag.py parallel --probe --mib 64 --quiet 8 --sidecar --skip-build
for scenario in copy move same; do
    "$python" scripts/finder_network_drag.py "$scenario" --probe --skip-build --slow
done
for scenario in move same lost; do
    "$python" scripts/finder_network_drag.py "$scenario" --mib 128 --probe --skip-build --slow
done
if "$python" -c 'import shutil, tempfile, sys; sys.exit(shutil.disk_usage(tempfile.gettempdir()).free < 65 << 30)'; then
    echo "Offline exFAT conversion, interruption and retained disk"
    MOUNTLY_MINIO="$minio" MOUNTLY_EXPAND_TEST=1 MOUNTLY_FORMAT_UPGRADE=1 "$python" scripts/fixtures.py
else
    echo "SKIP format upgrade needs 65 GiB free on the test volume"
fi
if "$python" -c 'import shutil, tempfile, sys; sys.exit(shutil.disk_usage(tempfile.gettempdir()).free < 129 << 30)'; then
    echo "Offline disk expansion and cancellation before exchange"
    MOUNTLY_MINIO="$minio" MOUNTLY_EXPAND_TEST=1 "$python" scripts/fixtures.py
else
    echo "SKIP disk expansion needs 129 GiB free on the test volume"
fi
echo "Two processes, suspended publications, interrupted uploads and recovery"
MOUNTLY_MINIO="$minio" MOUNTLY_TWO_MACS=1 "$python" scripts/fixtures.py
echo "Finder listings and reads during publication, followed by session loss"
MOUNTLY_MINIO="$minio" MOUNTLY_RESPONSIVE=1 MOUNTLY_RESPONSIVE_MOUNT=1 "$python" scripts/fixtures.py
MOUNTLY_MINIO="$minio" MOUNTLY_RESPONSIVE=1 MOUNTLY_RESPONSIVE_RESET=1 "$python" scripts/fixtures.py
echo "Session changes while indexing, approving or saving originals"
MOUNTLY_MINIO="$minio" MOUNTLY_PREPARE_RESET=1 "$python" scripts/fixtures.py
echo "Confirm reuse across S3 listings and version lookups"
"$python" scripts/history_load.py --mode transport --blocks 64 --mib-s 0 --delay-ms 0 --skip-build
echo "Cancel blocked S3 history reads before a stale response arrives"
MOUNTLY_MINIO="$minio" MOUNTLY_VERSION_RETIRE=1 "$python" scripts/fixtures.py
echo "Mounted directory lookups during a stalled download, followed by cache invalidation"
MOUNTLY_MINIO="$minio" MOUNTLY_PANEL_QUEUE=1 MOUNTLY_PANEL_MOUNT=1 "$python" scripts/fixtures.py
echo "Read-only inspection after an interrupted S3 batch"
MOUNTLY_MINIO="$minio" MOUNTLY_BATCH_RESTART=1 "$python" scripts/fixtures.py
echo "Persistent verified download after process exit"
MOUNTLY_MINIO="$minio" MOUNTLY_COPY_RESTART=1 "$python" scripts/fixtures.py
"$python" scripts/copy_volume.py
"$python" scripts/cache_volume.py
MOUNTLY_BATCH_RECEIPTS=1 swift test --skip-build --filter batchChoiceReviewsMaximumJournal
"$python" scripts/folder_lab.py
echo "Old bytes after reconnect, offline exports and explicit recovery in a fresh session"
MOUNTLY_MINIO="$minio" MOUNTLY_OLDER_ORIGIN=1 "$python" scripts/fixtures.py
echo "Process exits at journal, publication and verification boundaries"
MOUNTLY_MINIO="$minio" MOUNTLY_CRASH_WRITES=1 "$python" scripts/fixtures.py
echo "Mixed interruptions with independent writers and version accounting"
MOUNTLY_MINIO="$minio" MOUNTLY_LAB_STEPS=2000 MOUNTLY_LAB_SEED=81173 MOUNTLY_LAB_PAIR=1 \
    MOUNTLY_LAB_FAULTS=1 MOUNTLY_LAB_PREFIX=9 MOUNTLY_LAB_DUPLICATE=1 "$python" scripts/fixtures.py
MOUNTLY_MINIO="$minio" MOUNTLY_LAB_STEPS=2000 MOUNTLY_LAB_SEED=81173 MOUNTLY_LAB_PAIR=1 MOUNTLY_LAB_FAULTS=1 "$python" scripts/fixtures.py
echo "MinIO temporary credentials and uncertain multipart acknowledgement"
MOUNTLY_MINIO="$minio" MOUNTLY_STS_TEST=quick "$python" scripts/fixtures.py
echo "S3 storage classes"
MOUNTLY_MINIO="$minio" MOUNTLY_CLASS_TEST=1 "$python" scripts/fixtures.py
MOUNTLY_CLASS_TEST=1 "$python" scripts/fixtures.py
MOUNTLY_ARCHIVE_TEST=1 "$python" scripts/fixtures.py
MOUNTLY_MINIO="$minio" MOUNTLY_PARTS_TEST=1 "$python" scripts/fixtures.py
MOUNTLY_PARTS_TEST=1 "$python" scripts/fixtures.py
echo "Alternative S3 servers"
MOUNTLY_SYNC_ONLY=1 MOUNTLY_S3_SERVER="$MOUNTLY_RCLONE" "$python" scripts/fixtures.py
MOUNTLY_BUCKET_COPY_TEST=1 MOUNTLY_SYNC_ONLY=1 "$python" scripts/fixtures.py
for lang in pt-BR en; do
    echo "Interface $lang"
    MOUNTLY_RECEIVER_UI=1 scripts/smoke.sh "$lang"
    MOUNTLY_PROFILE_TEST=1 scripts/smoke.sh "$lang"
    MOUNTLY_PENDING_TEST=192 scripts/smoke.sh "$lang"
    MOUNTLY_RESUME_UI=1 scripts/smoke.sh "$lang"
    MOUNTLY_STORED_AUDIT_TEST=1 scripts/smoke.sh "$lang"
    MOUNTLY_COUNT_TEST=2000 scripts/smoke.sh "$lang"
    MOUNTLY_DIRECTORY_TEST=1 scripts/smoke.sh "$lang"
    MOUNTLY_RULE_CAPTIONS=1 scripts/smoke.sh "$lang"
    MOUNTLY_RULES_TEST=1 scripts/smoke.sh "$lang"
    MOUNTLY_BACKUP_TEST=1 scripts/smoke.sh "$lang"
    MOUNTLY_LIMIT_TEST=1 scripts/smoke.sh "$lang"
    MOUNTLY_REMOTE_CHOICES=1 scripts/smoke.sh "$lang"
    MOUNTLY_CLOUD_LOGIN=1 scripts/smoke.sh "$lang"
    "$python" scripts/dropbox_copy_lab.py --gui "$lang"
    "$python" scripts/dropbox_folders.py --gui "$lang"
    "$python" scripts/onedrive_copy_lab.py --gui "$lang"
    "$python" scripts/google_drive_copy_lab.py --gui "$lang"
    MOUNTLY_CONNECTION_EDITOR=1 scripts/smoke.sh "$lang"
    MOUNTLY_CACHE_UI=1 scripts/smoke.sh "$lang"
    MOUNTLY_PREVIEW_UI=1 scripts/smoke.sh "$lang"
    "$python" scripts/dav_rename_lab.py --ui "$lang"
    "$python" scripts/dav_rename_lab.py --ui "$lang" --duplicate
    MOUNTLY_BATCH_FOLDER_UI=1 "$python" scripts/dav_rename_lab.py --ui "$lang" --duplicate
    MOUNTLY_MINIO="$minio" MOUNTLY_S3_RENAMES=1 MOUNTLY_S3_RENAME_UI="$lang" "$python" scripts/fixtures.py
    MOUNTLY_BATCH_FOLDER_UI=1 MOUNTLY_MINIO="$minio" MOUNTLY_S3_DUPLICATES=1 MOUNTLY_DUPLICATE_UI="$lang" "$python" scripts/fixtures.py
    MOUNTLY_MINIO="$minio" MOUNTLY_S3_DUPLICATES=1 MOUNTLY_DUPLICATE_UI="$lang" "$python" scripts/fixtures.py
    scripts/smoke.sh "$lang"
    MOUNTLY_MINIO="$minio" MOUNTLY_LANG="$lang" MOUNTLY_EXPLORER_UI=1 "$python" scripts/fixtures.py
    MOUNTLY_MINIO="$minio" MOUNTLY_LANG="$lang" MOUNTLY_MOUNTED_WARNINGS=1 MOUNTLY_WARNING_OPTIMIZED=1 "$python" scripts/fixtures.py
    MOUNTLY_MINIO="$minio" MOUNTLY_LANG="$lang" MOUNTLY_REVIEW_PROGRESS=1 MOUNTLY_MANAGER_TEST=1 "$python" scripts/fixtures.py
    MOUNTLY_PROGRESS_TEST=1 MOUNTLY_EDIT_SMOKE=1 "$python" scripts/network_benchmark.py "$lang"
    cp ".build/views/$lang/review.png" ".build/views/$lang/manual.png"
    if "$python" -c 'import shutil, tempfile, sys; sys.exit(shutil.disk_usage(tempfile.gettempdir()).free < 65 << 30)'; then
        MOUNTLY_EDIT_SMOKE=1 MOUNTLY_LEGACY_EDIT_SMOKE=1 "$python" scripts/network_benchmark.py "$lang"
        cp ".build/views/$lang/review.png" ".build/views/$lang/legacy-review.png"
    fi
    MOUNTLY_EDIT_SMOKE=1 MOUNTLY_DRAFT_HISTORY_TEST=1 "$python" scripts/network_benchmark.py "$lang"
    MOUNTLY_EDIT_SMOKE=1 MOUNTLY_AUTO_SMOKE=1 "$python" scripts/network_benchmark.py "$lang"
    MOUNTLY_EDIT_SMOKE=1 MOUNTLY_EDITOR_SMOKE=1 "$python" scripts/network_benchmark.py "$lang"
done
echo "PASS release checks"
