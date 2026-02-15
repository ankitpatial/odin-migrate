package odbmate

import "core:strings"
import "core:fmt"

Database_URL :: struct {
	scheme:   string, // "postgres" or "postgresql"
	user:     string,
	password: string,
	host:     string, // includes port, e.g. "localhost:5432"
	database: string, // database name (path without leading /)
	options:  string, // raw query string, e.g. "sslmode=disable"
	raw:      string, // original URL
}

// parse_database_url parses a URL like:
//   postgres://user:password@host:port/dbname?sslmode=disable
// All returned strings are slices into the original url string (no allocations).
@(require_results)
parse_database_url :: proc(url: string) -> (result: Database_URL, ok: bool) {
	if url == "" {
		return {}, false
	}

	result.raw = url

	// Split scheme
	scheme_end := strings.index(url, "://")
	if scheme_end < 0 {
		return {}, false
	}

	result.scheme = url[:scheme_end]
	rest := url[scheme_end + 3:]

	// Split path (everything after first /) from authority
	path_start := strings.index(rest, "/")
	authority: string
	path_and_query: string

	if path_start < 0 {
		authority = rest
		path_and_query = ""
	} else {
		authority = rest[:path_start]
		path_and_query = rest[path_start + 1:]
	}

	// Split query string from path
	query_start := strings.index(path_and_query, "?")
	if query_start < 0 {
		result.database = path_and_query
		result.options = ""
	} else {
		result.database = path_and_query[:query_start]
		result.options = path_and_query[query_start + 1:]
	}

	// Split userinfo from host
	at_idx := strings.last_index(authority, "@")
	if at_idx < 0 {
		// No userinfo
		result.host = authority
	} else {
		userinfo := authority[:at_idx]
		result.host = authority[at_idx + 1:]

		// Split user:password
		colon_idx := strings.index(userinfo, ":")
		if colon_idx < 0 {
			result.user = userinfo
		} else {
			result.user = userinfo[:colon_idx]
			result.password = userinfo[colon_idx + 1:]
		}
	}

	if result.host == "" {
		return {}, false
	}

	return result, true
}

// connection_string_without_db returns a connection string pointing to the
// default "postgres" database. Used for CREATE/DROP DATABASE operations.
connection_string_without_db :: proc(
	parsed: Database_URL,
	allocator := context.allocator,
) -> string {
	b := strings.builder_make(allocator)
	fmt.sbprintf(&b, "%s://", parsed.scheme)

	if parsed.user != "" {
		fmt.sbprintf(&b, "%s", parsed.user)
		if parsed.password != "" {
			fmt.sbprintf(&b, ":%s", parsed.password)
		}
		strings.write_byte(&b, '@')
	}

	fmt.sbprintf(&b, "%s/postgres", parsed.host)

	if parsed.options != "" {
		fmt.sbprintf(&b, "?%s", parsed.options)
	}

	return strings.to_string(b)
}
