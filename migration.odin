package odbmate

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"

UP_MARKER :: "-- migrate:up"
DOWN_MARKER :: "-- migrate:down"

Migration :: struct {
	version:             string, // "20240101120000" -- 14-digit timestamp
	name:                string, // Full filename, e.g. "20240101120000_create_users.sql"
	path:                string, // Full filesystem path
	content:             string, // Raw file content (owned, must be freed)
	up_sql:              string, // SQL between "-- migrate:up" and "-- migrate:down"
	down_sql:            string, // SQL after "-- migrate:down" to EOF
	up_no_transaction:   bool, // true when "-- migrate:up transaction:false"
	down_no_transaction: bool, // true when "-- migrate:down transaction:false"
}

// parse_migration reads migration content and extracts the up/down SQL blocks.
// The returned up_sql and down_sql are slices into file_content (no allocation).
@(require_results)
parse_migration :: proc(file_content: string, file_path: string) -> (m: Migration, err: Error) {
	base := filepath.base(file_path)

	// Version is the first 14 characters (YYYYMMDDHHMMSS)
	if len(base) < 15 || base[14] != '_' {
		return {}, Parse_Error{file = file_path, message = "invalid migration filename format"}
	}

	m.version = base[:14]
	m.name = base
	m.path = file_path
	m.content = file_content

	up_idx := strings.index(file_content, UP_MARKER)
	if up_idx < 0 {
		return {}, Parse_Error{file = file_path, message = "missing '-- migrate:up' marker"}
	}

	// Check for "transaction:false" option on the up marker line
	up_line_end := strings.index(file_content[up_idx:], "\n")
	if up_line_end < 0 {
		up_line_end = len(file_content) - up_idx
	}
	up_line := file_content[up_idx:up_idx + up_line_end]
	m.up_no_transaction = strings.contains(up_line, "transaction:false")

	// Advance past the entire marker line (handles both \n and \r\n)
	up_start := up_idx + up_line_end
	if up_start < len(file_content) && file_content[up_start] == '\n' {
		up_start += 1
	} else if up_start + 1 < len(file_content) && file_content[up_start] == '\r' && file_content[up_start + 1] == '\n' {
		up_start += 2
	}

	down_idx := strings.index(file_content, DOWN_MARKER)
	if down_idx < 0 {
		// No down section
		m.up_sql = strings.trim_space(file_content[up_start:])
		m.down_sql = ""
	} else {
		m.up_sql = strings.trim_space(file_content[up_start:down_idx])

		// Check for "transaction:false" on the down marker line (independent of up)
		down_line_end := strings.index(file_content[down_idx:], "\n")
		if down_line_end < 0 {
			down_line_end = len(file_content) - down_idx
		}
		down_line := file_content[down_idx:down_idx + down_line_end]
		m.down_no_transaction = strings.contains(down_line, "transaction:false")

		// Advance past the entire down marker line (handles both \n and \r\n)
		down_start := down_idx + down_line_end
		if down_start < len(file_content) && file_content[down_start] == '\n' {
			down_start += 1
		} else if down_start + 1 < len(file_content) && file_content[down_start] == '\r' && file_content[down_start + 1] == '\n' {
			down_start += 2
		}
		m.down_sql = strings.trim_space(file_content[down_start:])
	}

	return m, nil
}

// find_migrations scans migrations_dir for *.sql files matching the
// YYYYMMDDHHMMSS_*.sql pattern, parses each, returns sorted by version.
@(require_results)
find_migrations :: proc(
	migrations_dir: string,
	allocator := context.allocator,
) -> (migrations: [dynamic]Migration, err: Error) {
	migrations = make([dynamic]Migration, allocator)

	dh, open_err := os.open(migrations_dir)
	if open_err != nil {
		return migrations, IO_Error{message = fmt.tprintf("cannot open migrations directory: %s", migrations_dir)}
	}
	defer os.close(dh)

	entries, read_err := os.read_dir(dh, -1, context.temp_allocator)
	if read_err != nil {
		return migrations, IO_Error{message = fmt.tprintf("cannot read migrations directory: %s", migrations_dir)}
	}

	for entry in entries {
		name := entry.name
		if !strings.has_suffix(name, ".sql") {
			continue
		}
		if len(name) < 15 || name[14] != '_' {
			continue
		}

		full_path := filepath.join({migrations_dir, name}, allocator) or_else ""
		if full_path == "" {
			return migrations, IO_Error{message = fmt.tprintf("cannot build path for: %s", name)}
		}
		content_bytes, file_err := os.read_entire_file(full_path, allocator)
		if file_err != nil {
			return migrations, IO_Error{message = fmt.tprintf("cannot read file: %s", full_path)}
		}

		content := string(content_bytes)
		m, parse_err := parse_migration(content, full_path)
		if parse_err != nil {
			return migrations, parse_err
		}

		append(&migrations, m)
	}

	// Sort by version (ascending)
	slice.sort_by(migrations[:], proc(a, b: Migration) -> bool {
		return a.version < b.version
	})

	return migrations, nil
}

// generate_version returns a version string based on the current UTC time.
// Format: "YYYYMMDDHHMMSS"
generate_version :: proc(allocator := context.allocator) -> string {
	now := time.now()
	y, mon, d := time.date(now)
	h, min, s := time.clock(now)
	return fmt.aprintf(
		"%04d%02d%02d%02d%02d%02d",
		y,
		int(mon),
		d,
		h,
		min,
		s,
		allocator = allocator,
	)
}

// new_migration_path returns the full path for a new migration file.
new_migration_path :: proc(
	migrations_dir: string,
	name: string,
	allocator := context.allocator,
) -> string {
	version := generate_version(context.temp_allocator)
	filename := fmt.aprintf("%s_%s.sql", version, name, allocator = context.temp_allocator)
	return filepath.join({migrations_dir, filename}, allocator) or_else ""
}

// load_directory_migrations parses migrations from the result of #load_directory.
// Filters for .sql files matching YYYYMMDDHHMMSS_*.sql, returns sorted by version.
//
// Usage:
//   MIGRATIONS :: #load_directory("db/migrations")
//   migrations, err := omg.load_directory_migrations(MIGRATIONS)
@(require_results)
load_directory_migrations :: proc(
	files: []runtime.Load_Directory_File,
) -> (migrations: [dynamic]Migration, err: Error) {
	migrations = make([dynamic]Migration)

	for f in files {
		if !strings.has_suffix(f.name, ".sql") {
			continue
		}
		if len(f.name) < 15 || f.name[14] != '_' {
			continue
		}

		content := string(f.data)
		m, parse_err := parse_migration(content, f.name)
		if parse_err != nil {
			return migrations, parse_err
		}

		append(&migrations, m)
	}

	slice.sort_by(migrations[:], proc(a, b: Migration) -> bool {
		return a.version < b.version
	})

	return migrations, nil
}

// migration_template returns the default content for a new migration file.
migration_template :: proc() -> string {
	return "-- migrate:up\n\n-- migrate:down\n"
}
