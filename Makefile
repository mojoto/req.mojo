PIXI_ENV ?= $(or $(PIXI_ENVIRONMENT_NAME),default)
PIXI_RUN = pixi run -e $(PIXI_ENV)
MOJO ?= $(PIXI_RUN) mojo
MOJO_FLAGS ?= --Werror -I .
PYTHON ?= $(PIXI_RUN) python
CFLAGS ?= -O2 -std=c11 -D_POSIX_C_SOURCE=200809L -D_DARWIN_C_SOURCE -Wall -Wextra -Werror
NATIVE_EXT := $(if $(filter Darwin,$(shell uname -s)),dylib,so)
NATIVE_FLAGS := $(if $(filter Darwin,$(shell uname -s)),-dynamiclib,-shared)

DOCS_DIR := website

.PHONY: install install-hooks native test-native test-deps test test-package test-docs build format clean doc-install doc-start doc-build doc-serve doc-clean

install:
	pixi install -e $(PIXI_ENV)
	$(MOJO) --version

install-hooks:
	@hooks_dir="$$(git rev-parse --git-common-dir)/hooks"; \
	mkdir -p "$$hooks_dir"; \
	if [ -e "$$hooks_dir/pre-commit" ] || [ -L "$$hooks_dir/pre-commit" ]; then \
		test "$$(readlink "$$hooks_dir/pre-commit")" = "$(CURDIR)/.githooks/pre-commit" || \
		{ echo "An existing pre-commit hook is installed; integrate .githooks/pre-commit manually." >&2; exit 1; }; \
	else \
		ln -s "$(CURDIR)/.githooks/pre-commit" "$$hooks_dir/pre-commit"; \
	fi

native: build/libreq_curl.$(NATIVE_EXT)

build/libreq_curl.$(NATIVE_EXT): req/_transports/_curl.c req/_transports/_codecs.h req/_transports/_download.h
	mkdir -p build
	$(CC) $(CFLAGS) -pthread -fPIC $(NATIVE_FLAGS) $< -lcurl -lz -o $@

test-deps:
	$(PYTHON) -m ensurepip
	$(PYTHON) -m pip install -r tests/requirements.txt

test-native: native
	$(CC) $(CFLAGS) -pthread tests/native/connection_endpoints.c -lcurl -lz -o build/connection-endpoints
	build/connection-endpoints
	$(CC) $(CFLAGS) -pthread tests/native/global_init.c -lcurl -lz -o build/global-init
	build/global-init
	$(CC) $(CFLAGS) -pthread tests/native/response_blocks.c -lcurl -lz -o build/response-blocks
	build/response-blocks

test: test-native
	REQ_MOJO="$(MOJO)" REQ_MOJO_FLAGS="$(MOJO_FLAGS)" $(PYTHON) tests/run_tests.py $(TEST_ARGS)

build: native
	mkdir -p build
	$(MOJO) precompile $(MOJO_FLAGS) req -o build/req.mojoc
	$(PYTHON) scripts/package_dependencies.py

test-package: build
	$(PYTHON) tests/test_package.py

test-docs:
	REQ_MOJO="$(MOJO)" $(PYTHON) tests/test_docs.py

format:
	$(MOJO) format req tests

clean:
	rm -rf build .req-test-* __pycache__
	find req tests -type d -name __pycache__ -prune -exec rm -rf {} +
	find req tests -type f \( -name '*.pyc' -o -name '*.pyo' \) -exec rm -f {} +

doc-install:
	npm --prefix $(DOCS_DIR) ci

doc-start:
	npm --prefix $(DOCS_DIR) start

doc-build:
	npm --prefix $(DOCS_DIR) run build

doc-serve:
	npm --prefix $(DOCS_DIR) run serve

doc-clean:
	npm --prefix $(DOCS_DIR) run clear
	rm -rf $(DOCS_DIR)/build
