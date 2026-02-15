package pg

import "core:c"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"

import odbmate ".."

// make_driver returns a populated Driver vtable for PostgreSQL.
make_driver :: proc() -> odbmate.Driver {
	return odbmate.Driver {
		open = pg_open,
		close = pg_close,
		ping = pg_ping,
		create_database = pg_create_database,
		drop_database = pg_drop_database,
		database_exists = pg_database_exists,
		create_migrations_table = pg_create_migrations_table,
		select_migrations = pg_select_migrations,
		insert_migration = pg_insert_migration,
		delete_migration = pg_delete_migration,
		exec = pg_exec,
		exec_in_tx = pg_exec_in_tx,
		dump_schema = pg_dump_schema,
		load_schema = pg_load_schema,
	}
}

// --- Internal helpers ---

@(private)
exec_query :: proc(conn: Conn, sql: cstring) -> odbmate.Error {
	res := exec(conn, sql)
	if res == nil {
		msg := string(error_message(conn))
		return odbmate.Db_Error{message = strings.clone(msg)}
	}
	defer clear(res)

	s := result_status(res)
	if s != .Command_OK && s != .Tuples_OK {
		msg := string(result_error_message(res))
		return odbmate.Db_Error{message = strings.clone(msg)}
	}
	return nil
}

@(private)
connect :: proc(url: string) -> (Conn, odbmate.Error) {
	url_c := strings.clone_to_cstring(url, context.temp_allocator)
	conn := connectdb(url_c)
	if conn == nil {
		return nil, odbmate.Db_Error{message = "failed to allocate connection"}
	}

	if status(conn) != .Ok {
		msg := string(error_message(conn))
		err_msg := strings.clone(msg)
		finish(conn)
		return nil, odbmate.Db_Error{message = err_msg}
	}

	// Suppress NOTICE messages (e.g. "relation already exists, skipping")
	exec_query(conn, "SET client_min_messages TO warning")

	return conn, nil
}

// --- Driver procedure implementations ---

@(private)
pg_open :: proc(url: string) -> (rawptr, odbmate.Error) {
	conn, err := connect(url)
	if err != nil {
		return nil, err
	}
	return rawptr(conn), nil
}

@(private)
pg_close :: proc(conn: rawptr) {
	if conn != nil {
		finish(Conn(conn))
	}
}

@(private)
pg_ping :: proc(url: string) -> bool {
	url_c := strings.clone_to_cstring(url, context.temp_allocator)
	return ping(url_c) == .OK
}

@(private)
pg_create_database :: proc(parsed_url: odbmate.Database_URL) -> odbmate.Error {
	admin_url := odbmate.connection_string_without_db(parsed_url, context.temp_allocator)
	conn, err := connect(admin_url)
	if err != nil {
		return err
	}
	defer finish(conn)

	sql := fmt.ctprintf("CREATE DATABASE \"%s\"", parsed_url.database)
	return exec_query(conn, sql)
}

@(private)
pg_drop_database :: proc(parsed_url: odbmate.Database_URL) -> odbmate.Error {
	admin_url := odbmate.connection_string_without_db(parsed_url, context.temp_allocator)
	conn, err := connect(admin_url)
	if err != nil {
		return err
	}
	defer finish(conn)

	sql := fmt.ctprintf("DROP DATABASE IF EXISTS \"%s\"", parsed_url.database)
	return exec_query(conn, sql)
}

@(private)
pg_database_exists :: proc(parsed_url: odbmate.Database_URL) -> (bool, odbmate.Error) {
	admin_url := odbmate.connection_string_without_db(parsed_url, context.temp_allocator)
	conn, err := connect(admin_url)
	if err != nil {
		return false, err
	}
	defer finish(conn)

	db_name_c := strings.clone_to_cstring(parsed_url.database, context.temp_allocator)
	param_values := [1][^]byte{([^]byte)(db_name_c)}

	res := exec_params(
		conn,
		"SELECT 1 FROM pg_database WHERE datname = $1",
		1,
		nil,
		raw_data(&param_values),
		nil,
		nil,
		.Text,
	)

	if res == nil {
		msg := string(error_message(conn))
		return false, odbmate.Db_Error{message = strings.clone(msg)}
	}
	defer clear(res)

	s := result_status(res)
	if s != .Tuples_OK {
		msg := string(result_error_message(res))
		return false, odbmate.Db_Error{message = strings.clone(msg)}
	}

	return n_tuples(res) > 0, nil
}

@(private)
pg_create_migrations_table :: proc(conn: rawptr, table_name: string) -> odbmate.Error {
	sql := fmt.ctprintf(
		`CREATE TABLE IF NOT EXISTS "%s" (version VARCHAR(128) PRIMARY KEY NOT NULL)`,
		table_name,
	)
	return exec_query(Conn(conn), sql)
}

@(private)
pg_select_migrations :: proc(
	conn: rawptr,
	table_name: string,
	allocator: mem.Allocator,
) -> (
	[]string,
	odbmate.Error,
) {
	sql := fmt.ctprintf(`SELECT version FROM "%s" ORDER BY version ASC`, table_name)

	res := exec(Conn(conn), sql)
	if res == nil {
		msg := string(error_message(Conn(conn)))
		return nil, odbmate.Db_Error{message = strings.clone(msg)}
	}
	defer clear(res)

	s := result_status(res)
	if s != .Tuples_OK {
		msg := string(result_error_message(res))
		return nil, odbmate.Db_Error{message = strings.clone(msg)}
	}

	count := int(n_tuples(res))
	versions := make([]string, count, allocator)

	for i: i32 = 0; i < i32(count); i += 1 {
		val := get_value(res, i, 0)
		versions[i] = strings.clone(string(cstring(val)), allocator)
	}

	return versions, nil
}

@(private)
pg_insert_migration :: proc(conn: rawptr, table_name: string, version: string) -> odbmate.Error {
	version_c := strings.clone_to_cstring(version, context.temp_allocator)
	param_values := [1][^]byte{([^]byte)(version_c)}

	query := fmt.ctprintf(`INSERT INTO "%s" (version) VALUES ($1)`, table_name)

	res := exec_params(Conn(conn), query, 1, nil, raw_data(&param_values), nil, nil, .Text)

	if res == nil {
		msg := string(error_message(Conn(conn)))
		return odbmate.Db_Error{message = strings.clone(msg)}
	}
	defer clear(res)

	s := result_status(res)
	if s != .Command_OK {
		msg := string(result_error_message(res))
		return odbmate.Db_Error{message = strings.clone(msg)}
	}

	return nil
}

@(private)
pg_delete_migration :: proc(conn: rawptr, table_name: string, version: string) -> odbmate.Error {
	version_c := strings.clone_to_cstring(version, context.temp_allocator)
	param_values := [1][^]byte{([^]byte)(version_c)}

	query := fmt.ctprintf(`DELETE FROM "%s" WHERE version = $1`, table_name)

	res := exec_params(Conn(conn), query, 1, nil, raw_data(&param_values), nil, nil, .Text)

	if res == nil {
		msg := string(error_message(Conn(conn)))
		return odbmate.Db_Error{message = strings.clone(msg)}
	}
	defer clear(res)

	s := result_status(res)
	if s != .Command_OK {
		msg := string(result_error_message(res))
		return odbmate.Db_Error{message = strings.clone(msg)}
	}

	return nil
}

@(private)
pg_exec :: proc(conn: rawptr, sql: string) -> odbmate.Error {
	sql_c := strings.clone_to_cstring(sql, context.temp_allocator)
	return exec_query(Conn(conn), sql_c)
}

@(private)
pg_exec_in_tx :: proc(conn: rawptr, sql: string) -> odbmate.Error {
	pgconn := Conn(conn)

	// BEGIN
	begin_err := exec_query(pgconn, "BEGIN")
	if begin_err != nil {
		return begin_err
	}

	// Execute the migration SQL
	sql_c := strings.clone_to_cstring(sql, context.temp_allocator)
	sql_err := exec_query(pgconn, sql_c)
	if sql_err != nil {
		// ROLLBACK on error
		exec_query(pgconn, "ROLLBACK")
		return sql_err
	}

	// COMMIT
	commit_err := exec_query(pgconn, "COMMIT")
	if commit_err != nil {
		exec_query(pgconn, "ROLLBACK")
		return commit_err
	}

	return nil
}

@(private)
pg_dump_schema :: proc(
	parsed_url: odbmate.Database_URL,
	migrations_table: string,
	schema_file: string,
) -> odbmate.Error {
	// Find pg_dump binary
	pg_dump_path := find_pg_dump()
	if pg_dump_path == "" {
		return odbmate.Db_Error{message = "pg_dump not found in PATH or common locations"}
	}

	// Build pg_dump command arguments
	args := [?]string {
		pg_dump_path,
		"--format=plain",
		"--encoding=UTF8",
		"--schema-only",
		"--no-privileges",
		"--no-owner",
		parsed_url.raw,
	}

	// Execute pg_dump using libc popen
	cmd := strings.join(args[:], " ", context.temp_allocator)
	cmd_c := strings.clone_to_cstring(cmd, context.temp_allocator)

	fp := _popen(cmd_c, "r")
	if fp == nil {
		return odbmate.Db_Error{message = "failed to execute pg_dump"}
	}
	defer _pclose(fp)

	// Read output
	output := strings.builder_make(context.temp_allocator)
	buf: [4096]byte
	for {
		n := _fread(&buf[0], 1, len(buf), fp)
		if n <= 0 {
			break
		}
		strings.write_bytes(&output, buf[:n])
	}

	schema := strip_pg_dump_artifacts(strings.to_string(output))

	// Now query the migrations table and append INSERT statements
	conn, conn_err := connect(parsed_url.raw)
	if conn_err != nil {
		return conn_err
	}
	defer finish(conn)

	migrations_sql := fmt.ctprintf(
		`SELECT version FROM "%s" ORDER BY version ASC`,
		migrations_table,
	)
	res := exec(conn, migrations_sql)
	if res != nil {
		defer clear(res)

		if result_status(res) == .Tuples_OK {
			count := int(n_tuples(res))
			if count > 0 {
				inserts := strings.builder_make(context.temp_allocator)
				strings.write_string(&inserts, "\n--\n-- Dbmate schema migrations\n--\n\n")
				for i: i32 = 0; i < i32(count); i += 1 {
					val := string(cstring(get_value(res, i, 0)))
					fmt.sbprintf(
						&inserts,
						"INSERT INTO public.\"%s\" (version) VALUES ('%s');\n",
						migrations_table,
						val,
					)
				}
				schema = strings.concatenate(
					{schema, strings.to_string(inserts)},
					context.temp_allocator,
				)
			}
		}
	}

	// Ensure directory exists
	dir := filepath.dir(schema_file, context.temp_allocator)
	if dir != "" && dir != "." {
		os.make_directory(dir)
	}

	// Write to file
	ok := os.write_entire_file(schema_file, transmute([]byte)schema)
	if !ok {
		return odbmate.IO_Error {
			message = fmt.tprintf("failed to write schema file: %s", schema_file),
		}
	}

	return nil
}

@(private)
pg_load_schema :: proc(conn: rawptr, schema_file: string) -> odbmate.Error {
	data, ok := os.read_entire_file(schema_file, context.temp_allocator)
	if !ok {
		return odbmate.IO_Error {
			message = fmt.tprintf("failed to read schema file: %s", schema_file),
		}
	}

	sql := string(data)
	if sql == "" {
		return nil
	}

	return pg_exec(conn, sql)
}

// --- Helpers ---

@(private)
find_pg_dump :: proc() -> string {
	paths := [?]string {
		"/opt/homebrew/opt/libpq/bin/pg_dump",
		"/usr/local/opt/libpq/bin/pg_dump",
		"/usr/bin/pg_dump",
		"/usr/local/bin/pg_dump",
	}

	for p in paths {
		if os.exists(p) {
			return p
		}
	}

	return "pg_dump"
}

// strip_pg_dump_artifacts removes lines that can cause compatibility issues:
// - \restrict / \unrestrict psql meta-commands (pg_dump 15.14+/16.10+/17.6+/18+)
// - SET transaction_timeout (pg_dump 17+, not supported on PG < 17)
@(private)
strip_pg_dump_artifacts :: proc(input: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	rest := input
	for len(rest) > 0 {
		nl := strings.index(rest, "\n")
		line: string
		if nl < 0 {
			line = rest
			rest = ""
		} else {
			line = rest[:nl]
			rest = rest[nl + 1:]
		}

		trimmed := strings.trim_left_space(line)
		if strings.has_prefix(trimmed, "\\restrict") ||
		   strings.has_prefix(trimmed, "\\unrestrict") ||
		   strings.has_prefix(trimmed, "SET transaction_timeout") {
			continue
		}

		strings.write_string(&b, line)
		if nl >= 0 {
			strings.write_byte(&b, '\n')
		}
	}
	return strings.to_string(b)
}

// libc popen/pclose for running external commands
foreign import libc "system:c"

@(default_calling_convention = "c")
foreign libc {
	@(link_name = "popen")
	_popen :: proc(command: cstring, mode: cstring) -> rawptr ---

	@(link_name = "pclose")
	_pclose :: proc(stream: rawptr) -> c.int ---

	@(link_name = "fread")
	_fread :: proc(ptr: rawptr, size: c.size_t, nmemb: c.size_t, stream: rawptr) -> c.size_t ---
}
