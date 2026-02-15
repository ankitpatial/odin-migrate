#!/usr/bin/env bash
#
# CLI integration tests for odbmate.
# Requires: PostgreSQL running locally, current user can connect without password.
#
# Usage:
#   ./tests/cli_test.sh                     # uses default postgres URL
#   DB_TEST_URL="postgres://..." ./tests/cli_test.sh  # custom URL
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BIN="$PROJECT_DIR/bin/odbmate"

DB_NAME="odbmate_cli_test"
DB_URL="${DB_TEST_URL:-"postgres://$(whoami)@localhost:5432/${DB_NAME}?sslmode=disable"}"
MIG_DIR=$(mktemp -d)
SCHEMA_FILE=$(mktemp)

PASSED=0
FAILED=0
TOTAL=0

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
BOLD='\033[1m'
RESET='\033[0m'

cleanup() {
    "$BIN" drop --url "$DB_URL" >/dev/null 2>&1 || true
    rm -rf "$MIG_DIR" "$SCHEMA_FILE"
}
trap cleanup EXIT

# --- Test helpers ---

assert_exit_0() {
    local desc="$1"
    shift
    TOTAL=$((TOTAL + 1))
    if output=$("$@" 2>&1); then
        PASSED=$((PASSED + 1))
        echo -e "  ${GREEN}PASS${RESET}  $desc"
    else
        FAILED=$((FAILED + 1))
        echo -e "  ${RED}FAIL${RESET}  $desc"
        echo "        command: $*"
        echo "        output:  $output"
    fi
}

assert_exit_nonzero() {
    local desc="$1"
    shift
    TOTAL=$((TOTAL + 1))
    if output=$("$@" 2>&1); then
        FAILED=$((FAILED + 1))
        echo -e "  ${RED}FAIL${RESET}  $desc (expected non-zero exit)"
        echo "        output: $output"
    else
        PASSED=$((PASSED + 1))
        echo -e "  ${GREEN}PASS${RESET}  $desc"
    fi
}

assert_output_contains() {
    local desc="$1"
    local expected="$2"
    shift 2
    TOTAL=$((TOTAL + 1))
    if output=$("$@" 2>&1) || true; then
        if echo "$output" | grep -qF "$expected"; then
            PASSED=$((PASSED + 1))
            echo -e "  ${GREEN}PASS${RESET}  $desc"
        else
            FAILED=$((FAILED + 1))
            echo -e "  ${RED}FAIL${RESET}  $desc"
            echo "        expected to contain: $expected"
            echo "        got: $output"
        fi
    fi
}

assert_output_not_contains() {
    local desc="$1"
    local unexpected="$2"
    shift 2
    TOTAL=$((TOTAL + 1))
    if output=$("$@" 2>&1) || true; then
        if echo "$output" | grep -qF "$unexpected"; then
            FAILED=$((FAILED + 1))
            echo -e "  ${RED}FAIL${RESET}  $desc"
            echo "        should NOT contain: $unexpected"
            echo "        got: $output"
        else
            PASSED=$((PASSED + 1))
            echo -e "  ${GREEN}PASS${RESET}  $desc"
        fi
    fi
}

assert_pg_table_exists() {
    local desc="$1"
    local table="$2"
    TOTAL=$((TOTAL + 1))
    if psql -d "$DB_NAME" -tAc "SELECT 1 FROM information_schema.tables WHERE table_name='$table'" 2>/dev/null | grep -q 1; then
        PASSED=$((PASSED + 1))
        echo -e "  ${GREEN}PASS${RESET}  $desc"
    else
        FAILED=$((FAILED + 1))
        echo -e "  ${RED}FAIL${RESET}  $desc"
    fi
}

assert_pg_table_not_exists() {
    local desc="$1"
    local table="$2"
    TOTAL=$((TOTAL + 1))
    if psql -d "$DB_NAME" -tAc "SELECT 1 FROM information_schema.tables WHERE table_name='$table'" 2>/dev/null | grep -q 1; then
        FAILED=$((FAILED + 1))
        echo -e "  ${RED}FAIL${RESET}  $desc"
    else
        PASSED=$((PASSED + 1))
        echo -e "  ${GREEN}PASS${RESET}  $desc"
    fi
}

assert_pg_migration_count() {
    local desc="$1"
    local expected="$2"
    TOTAL=$((TOTAL + 1))
    local count
    count=$(psql -d "$DB_NAME" -tAc "SELECT count(*) FROM schema_migrations" 2>/dev/null || echo "-1")
    if [ "$count" = "$expected" ]; then
        PASSED=$((PASSED + 1))
        echo -e "  ${GREEN}PASS${RESET}  $desc"
    else
        FAILED=$((FAILED + 1))
        echo -e "  ${RED}FAIL${RESET}  $desc (expected $expected, got $count)"
    fi
}

# --- Build ---

echo -e "${BOLD}Building...${RESET}"
make -C "$PROJECT_DIR" build >/dev/null 2>&1
echo ""

# --- Ensure clean state ---

cleanup 2>/dev/null || true

# ===========================
# TEST: --help
# ===========================
echo -e "${BOLD}[help/version]${RESET}"
assert_output_contains "--help shows usage" "Usage:" "$BIN" --help
assert_output_contains "-h shows usage" "Usage:" "$BIN" -h
assert_output_contains "help shows usage" "Usage:" "$BIN" help
assert_output_contains "--version shows version" "odbmate" "$BIN" --version
assert_exit_nonzero "no args exits with error" "$BIN"
assert_exit_nonzero "unknown command exits with error" "$BIN" foobar
echo ""

# ===========================
# TEST: error handling
# ===========================
echo -e "${BOLD}[error handling]${RESET}"
assert_output_contains "missing URL shows error" "database URL is required" "$BIN" migrate
assert_output_contains "new without name shows error" "migration name required" "$BIN" new
assert_output_contains "invalid URL shows error" "invalid database URL" "$BIN" migrate --url "not-a-url"
echo ""

# ===========================
# TEST: wait
# ===========================
echo -e "${BOLD}[wait]${RESET}"
assert_output_contains "wait detects running server" "ok" "$BIN" wait --url "$DB_URL"
echo ""

# ===========================
# TEST: create
# ===========================
echo -e "${BOLD}[create]${RESET}"
assert_output_contains "create creates database" "Created database" "$BIN" create --url "$DB_URL"
assert_output_contains "create is idempotent" "already exists" "$BIN" create --url "$DB_URL"
echo ""

# ===========================
# TEST: new
# ===========================
echo -e "${BOLD}[new]${RESET}"
assert_exit_0 "new creates migration file" "$BIN" new create_users --url "$DB_URL" -d "$MIG_DIR"
sleep 1
assert_exit_0 "new creates second migration" "$BIN" new add_posts --url "$DB_URL" -d "$MIG_DIR"

# Find migration files and add SQL content
MIG1=$(ls "$MIG_DIR"/*_create_users.sql)
MIG2=$(ls "$MIG_DIR"/*_add_posts.sql)

TOTAL=$((TOTAL + 1))
if [ -f "$MIG1" ] && [ -f "$MIG2" ]; then
    PASSED=$((PASSED + 1))
    echo -e "  ${GREEN}PASS${RESET}  migration files exist on disk"
else
    FAILED=$((FAILED + 1))
    echo -e "  ${RED}FAIL${RESET}  migration files missing"
fi

# Write migration SQL
cat > "$MIG1" <<'SQL'
-- migrate:up
CREATE TABLE users (
    id SERIAL PRIMARY KEY,
    name TEXT NOT NULL,
    email TEXT NOT NULL UNIQUE,
    created_at TIMESTAMP NOT NULL DEFAULT NOW()
);

-- migrate:down
DROP TABLE IF EXISTS users;
SQL

cat > "$MIG2" <<'SQL'
-- migrate:up
CREATE TABLE posts (
    id SERIAL PRIMARY KEY,
    user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    title TEXT NOT NULL,
    body TEXT,
    created_at TIMESTAMP NOT NULL DEFAULT NOW()
);

-- migrate:down
DROP TABLE IF EXISTS posts;
SQL
echo ""

# ===========================
# TEST: status (before migrate)
# ===========================
echo -e "${BOLD}[status - before migrate]${RESET}"
assert_output_contains "status shows pending migrations" "[ ]" "$BIN" status --url "$DB_URL" -d "$MIG_DIR"
assert_output_contains "status shows create_users" "create_users.sql" "$BIN" status --url "$DB_URL" -d "$MIG_DIR"
assert_output_contains "status shows add_posts" "add_posts.sql" "$BIN" status --url "$DB_URL" -d "$MIG_DIR"
echo ""

# ===========================
# TEST: migrate
# ===========================
echo -e "${BOLD}[migrate]${RESET}"
assert_output_contains "migrate applies migrations" "Applied 2 migration(s)" "$BIN" migrate --url "$DB_URL" -d "$MIG_DIR" -s "$SCHEMA_FILE" --no-dump-schema
assert_pg_table_exists "users table exists" "users"
assert_pg_table_exists "posts table exists" "posts"
assert_pg_table_exists "schema_migrations table exists" "schema_migrations"
assert_pg_migration_count "2 migration records" "2"
assert_output_contains "migrate again is no-op" "No pending migrations" "$BIN" migrate --url "$DB_URL" -d "$MIG_DIR" -s "$SCHEMA_FILE" --no-dump-schema
echo ""

# ===========================
# TEST: status (after migrate)
# ===========================
echo -e "${BOLD}[status - after migrate]${RESET}"
assert_output_contains "status shows applied" "[x]" "$BIN" status --url "$DB_URL" -d "$MIG_DIR"
assert_output_not_contains "no pending after migrate" "[ ]" "$BIN" status --url "$DB_URL" -d "$MIG_DIR"
echo ""

# ===========================
# TEST: rollback
# ===========================
echo -e "${BOLD}[rollback]${RESET}"
assert_output_contains "rollback undoes latest" "Rolled back 1 migration" "$BIN" rollback --url "$DB_URL" -d "$MIG_DIR" -s "$SCHEMA_FILE" --no-dump-schema
assert_pg_table_not_exists "posts table dropped" "posts"
assert_pg_table_exists "users table still exists" "users"
assert_pg_migration_count "1 migration record after rollback" "1"

# Status should show one applied, one pending
assert_output_contains "status: users applied" "[x]" "$BIN" status --url "$DB_URL" -d "$MIG_DIR"
assert_output_contains "status: posts pending" "[ ]" "$BIN" status --url "$DB_URL" -d "$MIG_DIR"
echo ""

# ===========================
# TEST: re-migrate after rollback
# ===========================
echo -e "${BOLD}[re-migrate]${RESET}"
assert_output_contains "re-migrate applies 1" "Applied 1 migration(s)" "$BIN" migrate --url "$DB_URL" -d "$MIG_DIR" -s "$SCHEMA_FILE" --no-dump-schema
assert_pg_table_exists "posts table recreated" "posts"
assert_pg_migration_count "2 migration records again" "2"
echo ""

# ===========================
# TEST: down (rollback all)
# ===========================
echo -e "${BOLD}[down]${RESET}"
assert_output_contains "down rolls back all" "Rolled back 2 migration(s)" "$BIN" down --url "$DB_URL" -d "$MIG_DIR" -s "$SCHEMA_FILE" --no-dump-schema
assert_pg_table_not_exists "users table dropped" "users"
assert_pg_table_not_exists "posts table dropped" "posts"
assert_pg_migration_count "0 migration records after down" "0"

# Down again should be no-op
assert_output_contains "down again is no-op" "Nothing to rollback" "$BIN" down --url "$DB_URL" -d "$MIG_DIR" -s "$SCHEMA_FILE" --no-dump-schema
echo ""

# ===========================
# TEST: up (create + migrate)
# ===========================
echo -e "${BOLD}[up]${RESET}"
# Drop first to test full up flow
"$BIN" drop --url "$DB_URL" >/dev/null 2>&1

# Capture up output to check both "Created database" and "Applied"
TOTAL=$((TOTAL + 1))
up_output=$("$BIN" up --url "$DB_URL" -d "$MIG_DIR" -s "$SCHEMA_FILE" --no-dump-schema 2>&1) || true
if echo "$up_output" | grep -qF "Created database" && echo "$up_output" | grep -qF "Applied 2 migration(s)"; then
    PASSED=$((PASSED + 1))
    echo -e "  ${GREEN}PASS${RESET}  up creates database and applies migrations"
else
    FAILED=$((FAILED + 1))
    echo -e "  ${RED}FAIL${RESET}  up creates database and applies migrations"
    echo "        got: $up_output"
fi

# Up again should be no-op (db exists, no pending)
assert_output_contains "up again is no-op" "No pending migrations" "$BIN" up --url "$DB_URL" -d "$MIG_DIR" -s "$SCHEMA_FILE" --no-dump-schema

# Verify state after up
assert_pg_table_exists "users table after up" "users"
assert_pg_table_exists "posts table after up" "posts"
assert_pg_migration_count "2 records after up" "2"
echo ""

# ===========================
# TEST: dump
# ===========================
echo -e "${BOLD}[dump]${RESET}"
assert_output_contains "dump writes schema" "Wrote:" "$BIN" dump --url "$DB_URL" -d "$MIG_DIR" -s "$SCHEMA_FILE"

TOTAL=$((TOTAL + 1))
if [ -s "$SCHEMA_FILE" ]; then
    PASSED=$((PASSED + 1))
    echo -e "  ${GREEN}PASS${RESET}  schema file is non-empty"
else
    FAILED=$((FAILED + 1))
    echo -e "  ${RED}FAIL${RESET}  schema file is empty"
fi

TOTAL=$((TOTAL + 1))
if grep -q "CREATE TABLE" "$SCHEMA_FILE"; then
    PASSED=$((PASSED + 1))
    echo -e "  ${GREEN}PASS${RESET}  schema contains CREATE TABLE"
else
    FAILED=$((FAILED + 1))
    echo -e "  ${RED}FAIL${RESET}  schema missing CREATE TABLE"
fi

TOTAL=$((TOTAL + 1))
if grep -q "INSERT INTO" "$SCHEMA_FILE"; then
    PASSED=$((PASSED + 1))
    echo -e "  ${GREEN}PASS${RESET}  schema contains migration INSERTs"
else
    FAILED=$((FAILED + 1))
    echo -e "  ${RED}FAIL${RESET}  schema missing migration INSERTs"
fi

TOTAL=$((TOTAL + 1))
if ! grep -q "transaction_timeout" "$SCHEMA_FILE"; then
    PASSED=$((PASSED + 1))
    echo -e "  ${GREEN}PASS${RESET}  schema strips transaction_timeout"
else
    FAILED=$((FAILED + 1))
    echo -e "  ${RED}FAIL${RESET}  schema still contains transaction_timeout"
fi
echo ""

# ===========================
# TEST: load
# ===========================
echo -e "${BOLD}[load]${RESET}"
# Drop and recreate to test load from schema
"$BIN" drop --url "$DB_URL" >/dev/null 2>&1
"$BIN" create --url "$DB_URL" >/dev/null 2>&1
assert_output_contains "load restores schema" "Schema loaded successfully" "$BIN" load --url "$DB_URL" -s "$SCHEMA_FILE"
assert_pg_table_exists "users table after load" "users"
assert_pg_table_exists "posts table after load" "posts"
assert_pg_migration_count "2 records after load" "2"
echo ""

# ===========================
# TEST: drop
# ===========================
echo -e "${BOLD}[drop]${RESET}"
assert_output_contains "drop drops database" "Dropped database" "$BIN" drop --url "$DB_URL"
assert_output_contains "drop is idempotent" "does not exist" "$BIN" drop --url "$DB_URL"
echo ""

# ===========================
# Summary
# ===========================
echo -e "${BOLD}========================================${RESET}"
if [ "$FAILED" -eq 0 ]; then
    echo -e "${GREEN}${BOLD}All $TOTAL tests passed.${RESET}"
else
    echo -e "${RED}${BOLD}$FAILED of $TOTAL tests failed.${RESET}"
fi
echo -e "${BOLD}========================================${RESET}"

exit "$FAILED"
