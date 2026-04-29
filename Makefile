ODIN     := odin
OUT_DIR  := bin
OUT_BASE := dbm

# --- Host detection -----------------------------------------------------
# Native Windows make defines OS=Windows_NT. MSYS2 does not — its `uname -s`
# returns MINGW64_NT-* / MSYS_NT-*, which we normalise to "windows" below.
ifeq ($(OS),Windows_NT)
  HOST_OS := windows
  EXE     := .exe
else
  UNAME_S := $(shell uname -s)
  ifneq (,$(filter MINGW% MSYS% CYGWIN%,$(UNAME_S)))
    HOST_OS := windows
    EXE     := .exe
  else
    HOST_OS := $(shell echo $(UNAME_S) | tr A-Z a-z)
    EXE     :=
  endif
endif
OUT := $(OUT_DIR)/$(OUT_BASE)$(EXE)

# --- libpq location -----------------------------------------------------
# Priority: 1) PQ_LIB_DIR / PQ_BIN_DIR override  2) pg_config  3) OS guess.
# `?=` lets a caller override without editing this file: `make build PQ_LIB_DIR=...`.
PQ_LIB_DIR ?= $(shell pg_config --libdir 2>/dev/null)
PQ_BIN_DIR ?= $(shell pg_config --bindir 2>/dev/null)

ifeq ($(strip $(PQ_LIB_DIR)),)
  ifeq ($(HOST_OS),darwin)
    # Apple Silicon first, then Intel. `wildcard` returns empty for missing
    # paths, so `firstword` picks whichever actually exists on this machine.
    PQ_LIB_DIR := $(firstword $(wildcard \
        /opt/homebrew/opt/libpq/lib \
        /usr/local/opt/libpq/lib))
    PQ_BIN_DIR := $(firstword $(wildcard \
        /opt/homebrew/opt/libpq/bin \
        /usr/local/opt/libpq/bin))
  else ifeq ($(HOST_OS),windows)
    # MSYS2 default when libpq comes from `pacman -S mingw-w64-x86_64-postgresql`.
    PQ_LIB_DIR := $(firstword $(wildcard /mingw64/lib))
    PQ_BIN_DIR := $(firstword $(wildcard /mingw64/bin))
  endif
endif

# --- Linker flags -------------------------------------------------------
# NOTE: assumes Odin's default MSVC linker on Windows. If you switch to
# `-linker:lld` or a MinGW toolchain, change `/LIBPATH:` to `-L`.
# We deliberately avoid `$(if ...)` here because GNU make treats commas
# inside its function args as separators, which would truncate the GNU
# `-Wl,-rpath,...` value at the first comma. `check-pq` already guards
# against an empty PQ_LIB_DIR before any build target runs.
ifeq ($(HOST_OS),windows)
  EXTRA_FLAGS := -extra-linker-flags:"/LIBPATH:\"$(PQ_LIB_DIR)\""
else
  EXTRA_FLAGS := -extra-linker-flags:"-L$(PQ_LIB_DIR) -Wl,-rpath,$(PQ_LIB_DIR)"
endif

# --- Targets ------------------------------------------------------------
.PHONY: build build-release run test clean check-pq package-windows

check-pq:
	@if [ -z "$(PQ_LIB_DIR)" ]; then \
	  echo "ERROR: libpq not found."; \
	  echo "  Set PQ_LIB_DIR explicitly, or install libpq:"; \
	  echo "    macOS:   brew install libpq"; \
	  echo "    Debian:  apt install libpq-dev"; \
	  echo "    Fedora:  dnf install libpq-devel"; \
	  echo "    Windows: pacman -S mingw-w64-x86_64-postgresql   (MSYS2)"; \
	  echo "             or install PostgreSQL and add its bin/ to PATH"; \
	  exit 1; \
	fi
	@echo "Using libpq from: $(PQ_LIB_DIR)"

$(OUT_DIR):
	mkdir -p $(OUT_DIR)

build: check-pq | $(OUT_DIR)
	$(ODIN) build cli -out:$(OUT) $(EXTRA_FLAGS)

build-release: check-pq | $(OUT_DIR)
	$(ODIN) build cli -out:$(OUT) -o:speed $(EXTRA_FLAGS)

run: build
	./$(OUT)

test: build
	./tests/cli_test.sh

clean:
	rm -f $(OUT_DIR)/$(OUT_BASE) $(OUT_DIR)/$(OUT_BASE).exe $(OUT_DIR)/*.dll

# DLLs libpq depends on at runtime. Names vary across PG versions and OpenSSL
# major versions; we copy whichever exist and silently skip the rest.
WIN_DLLS := libpq.dll \
            libssl-3-x64.dll libcrypto-3-x64.dll \
            libssl-1_1-x64.dll libcrypto-1_1-x64.dll \
            libintl-9.dll libintl-8.dll \
            libiconv-2.dll libwinpthread-1.dll zlib1.dll

package-windows: build-release
	@if [ "$(HOST_OS)" != "windows" ]; then \
	  echo "ERROR: package-windows must be run on a Windows host (got $(HOST_OS))"; exit 1; \
	fi
	@if [ -z "$(PQ_BIN_DIR)" ]; then \
	  echo "ERROR: PQ_BIN_DIR not set and 'pg_config --bindir' failed."; \
	  echo "  Set PQ_BIN_DIR=/path/to/postgres/bin and retry."; exit 1; \
	fi
	@echo "Copying runtime DLLs from $(PQ_BIN_DIR) to $(OUT_DIR)/"
	@for dll in $(WIN_DLLS); do \
	  if [ -f "$(PQ_BIN_DIR)/$$dll" ]; then \
	    cp "$(PQ_BIN_DIR)/$$dll" "$(OUT_DIR)/" && echo "  + $$dll"; \
	  fi; \
	done
	@echo "Done. $(OUT_DIR)/ is now self-contained."
