#!/usr/bin/env bash
# Rebuild DbShooterRating member-number indexes by renaming them, regenerating
# Isar schema, and opening the database so Isar recreates the indexes from live
# objects. Original index names are restored afterward.
#
# Close the desktop app first. This script refuses to run if the local research
# API is up, or if db/database.isar is open.
#
#   ./bin/rebuild_member_number_indexes.sh
#
# Optional env:
#   SSA_INDEX_REBUILD_SUFFIX   default: Rebuild
#   SSA_SKIP_PROBE             set to 1 to skip the before/after probes

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

DB_FILE="db/database.isar"
SCHEMA_FILE="lib/data/database/analyst_database.dart"
KNOWN_ORIGINAL="knownMemberNumbers"
POSSIBLE_ORIGINAL="allPossibleMemberNumbers"
SUFFIX="${SSA_INDEX_REBUILD_SUFFIX:-Rebuild}"
KNOWN_REBUILD="${KNOWN_ORIGINAL}${SUFFIX}"
POSSIBLE_REBUILD="${POSSIBLE_ORIGINAL}${SUFFIX}"
RESEARCH_HEALTH="http://127.0.0.1:6578/research/health"

restore_original_names() {
  if [[ -f "$SCHEMA_FILE" ]]; then
    sed -i \
      -e "s/knownMemberNumbersIndex = \"${KNOWN_REBUILD}\"/knownMemberNumbersIndex = \"${KNOWN_ORIGINAL}\"/" \
      -e "s/allPossibleMemberNumbersIndex = \"${POSSIBLE_REBUILD}\"/allPossibleMemberNumbersIndex = \"${POSSIBLE_ORIGINAL}\"/" \
      "$SCHEMA_FILE"
  fi
}

restore_original_schema() {
  restore_original_names
  echo "Restoring generated schema for original index names"
  dart run build_runner build --delete-conflicting-outputs
}

if [[ ! -f "$DB_FILE" ]]; then
  echo "Database not found: $DB_FILE" >&2
  exit 1
fi

if curl -sf -m 1 "$RESEARCH_HEALTH" >/dev/null 2>&1; then
  echo "Local research API is up at $RESEARCH_HEALTH. Close the desktop app first." >&2
  exit 1
fi

if command -v lsof >/dev/null 2>&1; then
  if lsof "$DB_FILE" >/dev/null 2>&1; then
    echo "$DB_FILE is open. Close the desktop app and any DB tools first." >&2
    lsof "$DB_FILE" >&2 || true
    exit 1
  fi
fi

if ! grep -q "knownMemberNumbersIndex = \"${KNOWN_ORIGINAL}\"" "$SCHEMA_FILE"; then
  echo "Expected original index name ${KNOWN_ORIGINAL} in $SCHEMA_FILE" >&2
  exit 1
fi
if ! grep -q "allPossibleMemberNumbersIndex = \"${POSSIBLE_ORIGINAL}\"" "$SCHEMA_FILE"; then
  echo "Expected original index name ${POSSIBLE_ORIGINAL} in $SCHEMA_FILE" >&2
  exit 1
fi

echo "Probing current member-number indexes"
if [[ "${SSA_SKIP_PROBE:-0}" != "1" ]]; then
  set +e
  dart run bin/probe_member_number_indexes.dart
  probe_status=$?
  set -e
  echo "Pre-repair probe exit: $probe_status"
  if [[ "$probe_status" -eq 0 ]]; then
    echo "Index lookups already succeed. Rebuild is still available, continuing."
  fi
fi

echo "Renaming indexes to ${KNOWN_REBUILD} / ${POSSIBLE_REBUILD}"
sed -i \
  -e "s/knownMemberNumbersIndex = \"${KNOWN_ORIGINAL}\"/knownMemberNumbersIndex = \"${KNOWN_REBUILD}\"/" \
  -e "s/allPossibleMemberNumbersIndex = \"${POSSIBLE_ORIGINAL}\"/allPossibleMemberNumbersIndex = \"${POSSIBLE_REBUILD}\"/" \
  "$SCHEMA_FILE"

trap restore_original_schema EXIT

echo "Regenerating Isar schema for rebuild names"
dart run build_runner build --delete-conflicting-outputs

echo "Opening database to rebuild indexes from live objects"
dart run bin/probe_member_number_indexes.dart

echo "Restoring original index names"
restore_original_names
trap - EXIT

echo "Regenerating Isar schema for original names"
dart run build_runner build --delete-conflicting-outputs

echo "Verifying original-name indexes"
dart run bin/probe_member_number_indexes.dart

echo "Member-number index rebuild finished"
