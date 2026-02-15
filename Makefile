ODIN := odin
OUT := bin/odbmate
PQ_LIB_DIR := $(shell pg_config --libdir 2>/dev/null || echo /opt/homebrew/opt/libpq/lib)
EXTRA_FLAGS := -extra-linker-flags:"-L$(PQ_LIB_DIR) -rpath $(PQ_LIB_DIR)"

.PHONY: build build-release run test clean

build:
	$(ODIN) build cli -out:$(OUT) $(EXTRA_FLAGS)

build-release:
	$(ODIN) build cli -out:$(OUT) -o:speed $(EXTRA_FLAGS)

run: build
	./$(OUT)

test: build
	./tests/cli_test.sh

clean:
	rm -f $(OUT)
