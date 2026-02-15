package odbmate

import "core:fmt"

Error :: union {
	Db_Error,
	Parse_Error,
	IO_Error,
	Config_Error,
}

Db_Error :: struct {
	message: string,
}

Parse_Error :: struct {
	file:    string,
	message: string,
}

IO_Error :: struct {
	message: string,
}

Config_Error :: struct {
	message: string,
}

error_message :: proc(err: Error) -> string {
	switch e in err {
	case Db_Error:
		return e.message
	case Parse_Error:
		return fmt.tprintf("%s: %s", e.file, e.message)
	case IO_Error:
		return e.message
	case Config_Error:
		return e.message
	case:
		return ""
	}
}
