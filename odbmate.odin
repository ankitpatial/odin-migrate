package odbmate

import "core:mem"
import "core:time"

Config :: struct {
	database_url:     string,
	migrations_dir:   string, // default: "./db/migrations"
	schema_file:      string, // default: "./db/schema.sql"
	migrations_table: string, // default: "schema_migrations"
	wait_timeout:     int, // seconds, default: 60
	no_dump_schema:   bool, // skip auto schema dump after migrate/rollback
}

default_config :: proc() -> Config {
	return Config {
		migrations_dir   = "./db/migrations",
		schema_file      = "./db/schema.sql",
		migrations_table = "schema_migrations",
		wait_timeout     = 60,
	}
}

// Driver contains procedure pointers for all database-specific operations.
Driver :: struct {
	// Connection management
	open:  proc(url: string) -> (rawptr, Error),
	close: proc(conn: rawptr),
	ping:  proc(url: string) -> bool,

	// Database-level operations (connects to default db internally)
	create_database: proc(parsed_url: Database_URL) -> Error,
	drop_database:   proc(parsed_url: Database_URL) -> Error,
	database_exists: proc(parsed_url: Database_URL) -> (bool, Error),

	// Migration table operations
	create_migrations_table: proc(conn: rawptr, table_name: string) -> Error,
	select_migrations:       proc(conn: rawptr, table_name: string, allocator: mem.Allocator) -> ([]string, Error),
	insert_migration:        proc(conn: rawptr, table_name: string, version: string) -> Error,
	delete_migration:        proc(conn: rawptr, table_name: string, version: string) -> Error,

	// SQL execution
	exec:       proc(conn: rawptr, sql: string) -> Error,
	exec_in_tx: proc(conn: rawptr, sql: string) -> Error,

	// Schema operations
	dump_schema: proc(parsed_url: Database_URL, migrations_table: string, schema_file: string) -> Error,
	load_schema: proc(conn: rawptr, schema_file: string) -> Error,
}

// DB is the main orchestrator.
DB :: struct {
	config: Config,
	driver: Driver,
	conn:   rawptr, // open connection, nil until open() called
	url:    Database_URL, // parsed URL
}

// Status_Entry represents one migration's status.
Status_Entry :: struct {
	version: string,
	name:    string,
	applied: bool,
}

// Migrate_Result holds outcome of a migrate operation.
Migrate_Result :: struct {
	applied: [dynamic]string, // names of migrations that were applied
}

// Rollback_Result holds outcome of a rollback operation.
Rollback_Result :: struct {
	rolled_back: [dynamic]string, // names of migrations that were rolled back
}

// Creates a new DB instance. Does not open a connection.
@(require_results)
make_db :: proc(config: Config, driver: Driver) -> (db: DB, err: Error) {
	if config.database_url == "" {
		return {}, Config_Error{message = "database URL is required (set --url or DATABASE_URL)"}
	}

	parsed, ok := parse_database_url(config.database_url)
	if !ok {
		return {}, Config_Error{message = "invalid database URL"}
	}

	return DB{config = config, driver = driver, url = parsed}, nil
}

// Opens the database connection.
db_open :: proc(db: ^DB) -> Error {
	conn, err := db.driver.open(db.config.database_url)
	if err != nil {
		return err
	}
	db.conn = conn
	return nil
}

// Closes the database connection.
db_close :: proc(db: ^DB) {
	if db.conn != nil {
		db.driver.close(db.conn)
		db.conn = nil
	}
}

// Returns the database name from the parsed URL.
db_name :: proc(db: ^DB) -> string {
	return db.url.database
}

// create creates the database. Returns true if created, false if already existed.
@(require_results)
db_create :: proc(db: ^DB) -> (created: bool, err: Error) {
	exists, exists_err := db.driver.database_exists(db.url)
	if exists_err != nil {
		return false, exists_err
	}
	if exists {
		return false, nil
	}

	create_err := db.driver.create_database(db.url)
	if create_err != nil {
		return false, create_err
	}

	return true, nil
}

// drop drops the database. Returns true if dropped, false if didn't exist.
@(require_results)
db_drop :: proc(db: ^DB) -> (dropped: bool, err: Error) {
	exists, exists_err := db.driver.database_exists(db.url)
	if exists_err != nil {
		return false, exists_err
	}
	if !exists {
		return false, nil
	}

	// Close existing connection before dropping
	db_close(db)

	drop_err := db.driver.drop_database(db.url)
	if drop_err != nil {
		return false, drop_err
	}

	return true, nil
}

// --- Core "_with" variants: accept caller-supplied migrations ---
// Use these when migrations are embedded or loaded from a non-filesystem source.

// db_migrate_with runs pending up migrations from the supplied list.
@(require_results)
db_migrate_with :: proc(db: ^DB, all_migrations: []Migration) -> (result: Migrate_Result, err: Error) {
	result.applied = make([dynamic]string)

	table_err := db.driver.create_migrations_table(db.conn, db.config.migrations_table)
	if table_err != nil {
		return result, table_err
	}

	if len(all_migrations) == 0 {
		return result, nil
	}

	applied, sel_err := db.driver.select_migrations(db.conn, db.config.migrations_table, context.allocator)
	if sel_err != nil {
		return result, sel_err
	}
	defer delete(applied)

	applied_set := make(map[string]bool, len(applied), context.temp_allocator)
	for v in applied {
		applied_set[v] = true
	}

	for m in all_migrations {
		if m.version in applied_set {
			continue
		}

		exec_err: Error
		if m.up_no_transaction {
			exec_err = db.driver.exec(db.conn, m.up_sql)
		} else {
			exec_err = db.driver.exec_in_tx(db.conn, m.up_sql)
		}
		if exec_err != nil {
			return result, exec_err
		}

		ins_err := db.driver.insert_migration(db.conn, db.config.migrations_table, m.version)
		if ins_err != nil {
			return result, ins_err
		}

		append(&result.applied, m.name)
	}

	if !db.config.no_dump_schema && len(result.applied) > 0 {
		dump_err := db_dump(db)
		if dump_err != nil {
			return result, dump_err
		}
	}

	return result, nil
}

// db_up_with creates the database (if needed) and runs pending migrations from the supplied list.
@(require_results)
db_up_with :: proc(db: ^DB, all_migrations: []Migration) -> (was_created: bool, mig_result: Migrate_Result, err: Error) {
	create_err: Error
	was_created, create_err = db_create(db)
	if create_err != nil {
		return false, {}, create_err
	}

	open_err := db_open(db)
	if open_err != nil {
		return was_created, {}, open_err
	}

	migrate_err: Error
	mig_result, migrate_err = db_migrate_with(db, all_migrations)
	return was_created, mig_result, migrate_err
}

// db_rollback_with rolls back the most recent migration using the supplied list.
@(require_results)
db_rollback_with :: proc(db: ^DB, all_migrations: []Migration) -> (result: Rollback_Result, err: Error) {
	result.rolled_back = make([dynamic]string)

	table_err := db.driver.create_migrations_table(db.conn, db.config.migrations_table)
	if table_err != nil {
		return result, table_err
	}

	applied, sel_err := db.driver.select_migrations(db.conn, db.config.migrations_table, context.allocator)
	if sel_err != nil {
		return result, sel_err
	}
	defer delete(applied)

	if len(applied) == 0 {
		return result, nil
	}

	latest_version := applied[len(applied) - 1]

	for m in all_migrations {
		if m.version == latest_version {
			if m.down_sql == "" {
				return result, Db_Error{message = "migration has no down SQL"}
			}

			exec_err: Error
			if m.down_no_transaction {
				exec_err = db.driver.exec(db.conn, m.down_sql)
			} else {
				exec_err = db.driver.exec_in_tx(db.conn, m.down_sql)
			}
			if exec_err != nil {
				return result, exec_err
			}

			del_err := db.driver.delete_migration(db.conn, db.config.migrations_table, m.version)
			if del_err != nil {
				return result, del_err
			}

			append(&result.rolled_back, m.name)

			if !db.config.no_dump_schema {
				dump_err := db_dump(db)
				if dump_err != nil {
					return result, dump_err
				}
			}

			return result, nil
		}
	}

	return result, Db_Error{message = "migration file not found for latest applied version"}
}

// db_down_with rolls back ALL applied migrations in reverse order using the supplied list.
@(require_results)
db_down_with :: proc(db: ^DB, all_migrations: []Migration) -> (result: Rollback_Result, err: Error) {
	result.rolled_back = make([dynamic]string)

	table_err := db.driver.create_migrations_table(db.conn, db.config.migrations_table)
	if table_err != nil {
		return result, table_err
	}

	applied, sel_err := db.driver.select_migrations(db.conn, db.config.migrations_table, context.allocator)
	if sel_err != nil {
		return result, sel_err
	}
	defer delete(applied)

	if len(applied) == 0 {
		return result, nil
	}

	// Build index lookup by version
	migration_map := make(map[string]int, len(all_migrations), context.temp_allocator)
	for m, idx in all_migrations {
		migration_map[m.version] = idx
	}

	#reverse for version in applied {
		idx, ok := migration_map[version]
		if !ok {
			return result, Db_Error{message = "migration file not found for applied version"}
		}
		m := all_migrations[idx]

		if m.down_sql == "" {
			return result, Db_Error{message = "migration has no down SQL"}
		}

		exec_err: Error
		if m.down_no_transaction {
			exec_err = db.driver.exec(db.conn, m.down_sql)
		} else {
			exec_err = db.driver.exec_in_tx(db.conn, m.down_sql)
		}
		if exec_err != nil {
			return result, exec_err
		}

		del_err := db.driver.delete_migration(db.conn, db.config.migrations_table, m.version)
		if del_err != nil {
			return result, del_err
		}

		append(&result.rolled_back, m.name)
	}

	if !db.config.no_dump_schema && len(result.rolled_back) > 0 {
		dump_err := db_dump(db)
		if dump_err != nil {
			return result, dump_err
		}
	}

	return result, nil
}

// db_status_with returns the status of all supplied migrations.
@(require_results)
db_status_with :: proc(db: ^DB, all_migrations: []Migration, allocator := context.allocator) -> (entries: [dynamic]Status_Entry, err: Error) {
	entries = make([dynamic]Status_Entry, allocator)

	table_err := db.driver.create_migrations_table(db.conn, db.config.migrations_table)
	if table_err != nil {
		return entries, table_err
	}

	applied, sel_err := db.driver.select_migrations(db.conn, db.config.migrations_table, context.temp_allocator)
	if sel_err != nil {
		return entries, sel_err
	}

	applied_set := make(map[string]bool, len(applied), context.temp_allocator)
	for v in applied {
		applied_set[v] = true
	}

	for m in all_migrations {
		append(
			&entries,
			Status_Entry{version = m.version, name = m.name, applied = m.version in applied_set},
		)
	}

	return entries, nil
}

// --- Filesystem-based convenience procs (delegate to _with variants) ---

// db_migrate finds migrations on disk and applies all pending.
@(require_results)
db_migrate :: proc(db: ^DB) -> (result: Migrate_Result, err: Error) {
	all_migrations, find_err := find_migrations(db.config.migrations_dir)
	if find_err != nil {
		return {applied = make([dynamic]string)}, find_err
	}

	return db_migrate_with(db, all_migrations[:])
}

// db_up creates the database (if needed) and runs all pending migrations from disk.
@(require_results)
db_up :: proc(db: ^DB) -> (was_created: bool, mig_result: Migrate_Result, err: Error) {
	all_migrations, find_err := find_migrations(db.config.migrations_dir)
	if find_err != nil {
		return false, {}, find_err
	}

	return db_up_with(db, all_migrations[:])
}

// db_rollback rolls back the most recent migration using files from disk.
@(require_results)
db_rollback :: proc(db: ^DB) -> (result: Rollback_Result, err: Error) {
	all_migrations, find_err := find_migrations(db.config.migrations_dir)
	if find_err != nil {
		return {rolled_back = make([dynamic]string)}, find_err
	}

	return db_rollback_with(db, all_migrations[:])
}

// db_down rolls back ALL applied migrations using files from disk.
@(require_results)
db_down :: proc(db: ^DB) -> (result: Rollback_Result, err: Error) {
	all_migrations, find_err := find_migrations(db.config.migrations_dir)
	if find_err != nil {
		return {rolled_back = make([dynamic]string)}, find_err
	}

	return db_down_with(db, all_migrations[:])
}

// db_status returns the status of all migrations found on disk.
@(require_results)
db_status :: proc(db: ^DB, allocator := context.allocator) -> (entries: [dynamic]Status_Entry, err: Error) {
	all_migrations, find_err := find_migrations(db.config.migrations_dir)
	if find_err != nil {
		return make([dynamic]Status_Entry, allocator), find_err
	}

	return db_status_with(db, all_migrations[:], allocator)
}

// dump writes the current schema to the schema file.
db_dump :: proc(db: ^DB) -> Error {
	return db.driver.dump_schema(db.url, db.config.migrations_table, db.config.schema_file)
}

// load reads the schema file and applies it.
db_load :: proc(db: ^DB) -> Error {
	return db.driver.load_schema(db.conn, db.config.schema_file)
}

// wait blocks until the database is available or timeout is reached.
// Calls on_try(attempt) before each ping; caller can use it for progress output.
db_wait :: proc(db: ^DB, on_try: proc(attempt: int) = nil) -> Error {
	timeout := db.config.wait_timeout
	if timeout <= 0 {
		timeout = 60
	}

	for i := 0; i < timeout; i += 1 {
		if on_try != nil {
			on_try(i)
		}
		if db.driver.ping(db.config.database_url) {
			return nil
		}
		time.sleep(1 * time.Second)
	}

	return Db_Error{message = "database not available within timeout"}
}
