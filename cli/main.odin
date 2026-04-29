package main

import "core:fmt"
import "core:os"
import "core:strings"

import odbmate ".."
import "../pg"

VERSION :: "0.1.0"

main :: proc() {
	args := os.args[1:]

	if len(args) == 0 {
		print_usage()
		os.exit(1)
	}

	command := args[0]

	// Handle help/version before parsing flags
	if command == "--help" || command == "-h" || command == "help" {
		print_usage()
		return
	}
	if command == "--version" || command == "-v" || command == "version" {
		fmt.printfln("odbmate %s", VERSION)
		return
	}

	// Parse flags from remaining args
	cmd_args := args[1:]
	opts := parse_flags(cmd_args)

	// Build config
	config := build_config(opts)

	// Handle "new" command separately (no DB connection needed)
	if command == "new" {
		cmd_new(cmd_args, config)
		return
	}

	// All other commands need a driver
	driver := pg.make_driver()

	switch command {
	case "up":
		cmd_up(config, driver)
	case "migrate":
		cmd_migrate(config, driver)
	case "rollback":
		cmd_rollback(config, driver)
	case "down":
		cmd_down(config, driver)
	case "status":
		cmd_status(config, driver)
	case "create":
		cmd_create(config, driver)
	case "drop":
		cmd_drop(config, driver)
	case "dump":
		cmd_dump(config, driver)
	case "load":
		cmd_load(config, driver)
	case "wait":
		cmd_wait(config, driver)
	case:
		fmt.eprintfln("Unknown command: %s", command)
		print_usage()
		os.exit(1)
	}
}

// --- Flag parsing ---

Options :: struct {
	url:              string,
	migrations_dir:   string,
	schema_file:      string,
	migrations_table: string,
	wait_timeout:     int,
	no_dump_schema:   bool,
}

parse_flags :: proc(args: []string) -> Options {
	opts: Options

	i := 0
	for i < len(args) {
		arg := args[i]

		if arg == "--url" || arg == "-u" {
			if i + 1 < len(args) {
				i += 1
				opts.url = args[i]
			}
		} else if arg == "--migrations-dir" || arg == "-d" {
			if i + 1 < len(args) {
				i += 1
				opts.migrations_dir = args[i]
			}
		} else if arg == "--schema-file" || arg == "-s" {
			if i + 1 < len(args) {
				i += 1
				opts.schema_file = args[i]
			}
		} else if arg == "--migrations-table" {
			if i + 1 < len(args) {
				i += 1
				opts.migrations_table = args[i]
			}
		} else if arg == "--wait-timeout" {
			if i + 1 < len(args) {
				i += 1
				val := 0
				for ch in args[i] {
					if ch >= '0' && ch <= '9' {
						val = val * 10 + int(ch - '0')
					}
				}
				opts.wait_timeout = val
			}
		} else if arg == "--no-dump-schema" {
			opts.no_dump_schema = true
		} else if strings.has_prefix(arg, "--url=") {
			opts.url = arg[len("--url="):]
		} else if strings.has_prefix(arg, "--migrations-dir=") {
			opts.migrations_dir = arg[len("--migrations-dir="):]
		} else if strings.has_prefix(arg, "--schema-file=") {
			opts.schema_file = arg[len("--schema-file="):]
		} else if strings.has_prefix(arg, "--migrations-table=") {
			opts.migrations_table = arg[len("--migrations-table="):]
		}

		i += 1
	}

	return opts
}

build_config :: proc(opts: Options) -> odbmate.Config {
	config := odbmate.default_config()

	// Database URL: CLI flag > env var
	if opts.url != "" {
		config.database_url = opts.url
	} else {
		env_url, found := os.lookup_env("DATABASE_URL", context.temp_allocator)
		if found {
			config.database_url = env_url
		}
	}

	if opts.migrations_dir != "" {
		config.migrations_dir = opts.migrations_dir
	}
	if opts.schema_file != "" {
		config.schema_file = opts.schema_file
	}
	if opts.migrations_table != "" {
		config.migrations_table = opts.migrations_table
	}
	if opts.wait_timeout != 0 {
		config.wait_timeout = opts.wait_timeout
	}
	config.no_dump_schema = opts.no_dump_schema

	return config
}

// --- Command implementations ---

cmd_new :: proc(args: []string, config: odbmate.Config) {
	// Find positional argument (migration name) -- skip flags and their values
	name := ""
	i := 0
	for i < len(args) {
		arg := args[i]
		// Skip known flags that take a value
		if arg == "--url" ||
		   arg == "-u" ||
		   arg == "--migrations-dir" ||
		   arg == "-d" ||
		   arg == "--schema-file" ||
		   arg == "-s" ||
		   arg == "--migrations-table" ||
		   arg == "--wait-timeout" {
			i += 2 // skip flag + its value
			continue
		}
		// Skip boolean flags and --key=value forms
		if strings.has_prefix(arg, "-") {
			i += 1
			continue
		}
		name = arg
		break
	}

	if name == "" {
		fmt.eprintln("Error: migration name required")
		fmt.eprintln("Usage: odbmate new <name>")
		os.exit(1)
	}

	// Ensure migrations directory exists (create parent directories too)
	if !os.exists(config.migrations_dir) {
		make_directory_recursive(config.migrations_dir)
	}

	path := odbmate.new_migration_path(config.migrations_dir, name)
	template := odbmate.migration_template()

	write_err := os.write_entire_file(path, transmute([]byte)template)
	if write_err != nil {
		fmt.eprintfln("Error: failed to create migration file: %s", path)
		os.exit(1)
	}

	fmt.printfln("Created: %s", path)
}

cmd_up :: proc(config: odbmate.Config, driver: odbmate.Driver) {
	db, err := odbmate.make_db(config, driver)
	if err != nil {
		fatal(err)
	}
	defer odbmate.db_close(&db)

	created, result, up_err := odbmate.db_up(&db)
	if up_err != nil {
		fatal(up_err)
	}

	if created {
		fmt.printfln("Created database %q.", odbmate.db_name(&db))
	}

	if len(result.applied) == 0 {
		fmt.println("No pending migrations.")
	} else {
		for name in result.applied {
			fmt.printfln("Applying: %s", name)
		}
		fmt.printfln("Applied %d migration(s).", len(result.applied))
	}
}

cmd_create :: proc(config: odbmate.Config, driver: odbmate.Driver) {
	db, err := odbmate.make_db(config, driver)
	if err != nil {
		fatal(err)
	}

	created, create_err := odbmate.db_create(&db)
	if create_err != nil {
		fatal(create_err)
	}

	if created {
		fmt.printfln("Created database %q.", odbmate.db_name(&db))
	} else {
		fmt.printfln("Database %q already exists.", odbmate.db_name(&db))
	}
}

cmd_drop :: proc(config: odbmate.Config, driver: odbmate.Driver) {
	db, err := odbmate.make_db(config, driver)
	if err != nil {
		fatal(err)
	}

	dropped, drop_err := odbmate.db_drop(&db)
	if drop_err != nil {
		fatal(drop_err)
	}

	if dropped {
		fmt.printfln("Dropped database %q.", odbmate.db_name(&db))
	} else {
		fmt.printfln("Database %q does not exist.", odbmate.db_name(&db))
	}
}

cmd_migrate :: proc(config: odbmate.Config, driver: odbmate.Driver) {
	db, err := odbmate.make_db(config, driver)
	if err != nil {
		fatal(err)
	}
	defer odbmate.db_close(&db)

	if open_err := odbmate.db_open(&db); open_err != nil {
		fatal(open_err)
	}

	result, migrate_err := odbmate.db_migrate(&db)
	if migrate_err != nil {
		fatal(migrate_err)
	}

	if len(result.applied) == 0 {
		fmt.println("No pending migrations.")
	} else {
		for name in result.applied {
			fmt.printfln("Applying: %s", name)
		}
		fmt.printfln("Applied %d migration(s).", len(result.applied))
	}
}

cmd_rollback :: proc(config: odbmate.Config, driver: odbmate.Driver) {
	db, err := odbmate.make_db(config, driver)
	if err != nil {
		fatal(err)
	}
	defer odbmate.db_close(&db)

	if open_err := odbmate.db_open(&db); open_err != nil {
		fatal(open_err)
	}

	result, rb_err := odbmate.db_rollback(&db)
	if rb_err != nil {
		fatal(rb_err)
	}

	if len(result.rolled_back) == 0 {
		fmt.println("Nothing to rollback.")
	} else {
		for name in result.rolled_back {
			fmt.printfln("Rolling back: %s", name)
		}
		fmt.printfln("Rolled back %d migration(s).", len(result.rolled_back))
	}
}

cmd_down :: proc(config: odbmate.Config, driver: odbmate.Driver) {
	db, err := odbmate.make_db(config, driver)
	if err != nil {
		fatal(err)
	}
	defer odbmate.db_close(&db)

	if open_err := odbmate.db_open(&db); open_err != nil {
		fatal(open_err)
	}

	result, down_err := odbmate.db_down(&db)
	if down_err != nil {
		fatal(down_err)
	}

	if len(result.rolled_back) == 0 {
		fmt.println("Nothing to rollback.")
	} else {
		for name in result.rolled_back {
			fmt.printfln("Rolling back: %s", name)
		}
		fmt.printfln("Rolled back %d migration(s).", len(result.rolled_back))
	}
}

cmd_status :: proc(config: odbmate.Config, driver: odbmate.Driver) {
	db, err := odbmate.make_db(config, driver)
	if err != nil {
		fatal(err)
	}
	defer odbmate.db_close(&db)

	if open_err := odbmate.db_open(&db); open_err != nil {
		fatal(open_err)
	}

	entries, status_err := odbmate.db_status(&db)
	if status_err != nil {
		fatal(status_err)
	}

	if len(entries) == 0 {
		fmt.println("No migrations found.")
		return
	}

	fmt.println()
	for entry in entries {
		marker := "[ ]"
		if entry.applied {
			marker = "[x]"
		}
		fmt.printfln("  %s  %s", marker, entry.name)
	}
	fmt.println()
}

cmd_dump :: proc(config: odbmate.Config, driver: odbmate.Driver) {
	db, err := odbmate.make_db(config, driver)
	if err != nil {
		fatal(err)
	}
	defer odbmate.db_close(&db)

	if dump_err := odbmate.db_dump(&db); dump_err != nil {
		fatal(dump_err)
	}

	fmt.printfln("Wrote: %s", config.schema_file)
}

cmd_load :: proc(config: odbmate.Config, driver: odbmate.Driver) {
	db, err := odbmate.make_db(config, driver)
	if err != nil {
		fatal(err)
	}
	defer odbmate.db_close(&db)

	if open_err := odbmate.db_open(&db); open_err != nil {
		fatal(open_err)
	}

	if load_err := odbmate.db_load(&db); load_err != nil {
		fatal(load_err)
	}

	fmt.println("Schema loaded successfully.")
}

cmd_wait :: proc(config: odbmate.Config, driver: odbmate.Driver) {
	db, err := odbmate.make_db(config, driver)
	if err != nil {
		fatal(err)
	}

	fmt.printf("Waiting for database")
	wait_err := odbmate.db_wait(&db, proc(attempt: int) {
		fmt.print(".")
	})

	if wait_err != nil {
		fmt.println(" timeout")
		fatal(wait_err)
	}

	fmt.println(" ok")
}

// --- Helpers ---

fatal :: proc(err: odbmate.Error) {
	msg := odbmate.error_message(err)
	fmt.eprintfln("Error: %s", msg)
	os.exit(1)
}

print_usage :: proc() {
	fmt.println("odbmate - database migration tool")
	fmt.println()
	fmt.println("Usage:")
	fmt.println("  odbmate <command> [flags]")
	fmt.println()
	fmt.println("Commands:")
	fmt.println("  new <name>    Create a new migration file")
	fmt.println("  up            Create database (if needed) and migrate")
	fmt.println("  migrate       Apply pending migrations")
	fmt.println("  rollback      Rollback the most recent migration")
	fmt.println("  down          Rollback all migrations")
	fmt.println("  status        Show migration status")
	fmt.println("  create        Create the database")
	fmt.println("  drop          Drop the database")
	fmt.println("  dump          Dump database schema to file")
	fmt.println("  load          Load schema file into database")
	fmt.println("  wait          Wait for database to be available")
	fmt.println()
	fmt.println("Flags:")
	fmt.println("  --url, -u <url>            Database URL (or set DATABASE_URL env)")
	fmt.println("  --migrations-dir, -d <dir> Migrations directory (default: ./db/migrations)")
	fmt.println("  --schema-file, -s <file>   Schema file path (default: ./db/schema.sql)")
	fmt.println("  --migrations-table <name>  Migrations table name (default: schema_migrations)")
	fmt.println("  --wait-timeout <seconds>   Timeout for wait command (default: 60)")
	fmt.println("  --no-dump-schema           Skip schema dump after migrate/rollback")
	fmt.println("  --help, -h                 Show this help")
	fmt.println("  --version, -v              Show version")
}

make_directory_recursive :: proc(path: string) {
	parts := strings.split(path, "/", context.temp_allocator)
	current := strings.builder_make(context.temp_allocator)

	for part in parts {
		if part == "" && strings.builder_len(current) == 0 {
			strings.write_byte(&current, '/')
			continue
		}
		if strings.builder_len(current) > 0 {
			last := strings.to_string(current)
			if last != "/" {
				strings.write_byte(&current, '/')
			}
		}
		strings.write_string(&current, part)
		dir := strings.to_string(current)
		if !os.exists(dir) {
			os.make_directory(dir)
		}
	}
}
