# Require Lens build. Runtime needs a stock Lua plus GNU coreutils/binutils;
# the build additionally needs Make, a C toolchain, curl, tar and sha256sum.
SHELL := /bin/sh
.DEFAULT_GOAL := help

VERSION := $(shell cat VERSION 2>/dev/null || echo unknown)
PREFIX ?= /usr/local
JOBS   ?= 2
export JOBS

CACHE := .cache
DEPS  := .deps
LUA_VERSIONS := 5.3.6 5.4.8 5.5.1
LUA_LEGACY   := 5.1.5 5.2.4
LUA_5_3_6_SHA := fc5fd69bb8736323f026672b1b7235da613d7177e72558893a0bdcd320466d60
LUA_5_4_8_SHA := 4f18ddae154e793e46eeab727c59ef1c0c0c2b744e7b94219710d76f530629ae
LUA_5_5_1_SHA := 1c4b4068d67061f2a2231ad2b5422e77acea1487ea9890f6320af614f4373dce
LUA_5_1_5_SHA := 2640fc56a795f29d28ef15e13c34a47e223960b0240e8cb0a82d9b0738695333
LUA_5_2_4_SHA := b9e2e4aad6789b3b63a056d442f7b39f0ecfca3ae0f1fc0ae4e9614401b69f4b
LUAJIT_REV := b82d612fe6d4d9901e63cb9fb9d7ddd201b03180
LUAJIT_SHA := f3d3ac2702e8fac5e7db30d8ac8092e5180113f769d6f5ae0ac88d1f79c2ae9e
FENNEL_REV := 9af5e47fa7ddea806544d15507412ddc51bd046d
FENNEL_SHA := a973de0008c06ef0b4ffd72cbac518c072bea7984dee9a8699b2b8cfcad5ae0d
FENNEL_ARCHIVE := fennel-$(FENNEL_REV).tar.gz
FENNEL_DIR := $(DEPS)/fennel-1.6.1
LPEG_1_1_0_SHA := 4b155d67d2246c1ffa7ad7bc466c1ea899bbc40fef0257cc9c03cecbaed4352a

.PHONY: help bootstrap build test test-matrix test-fennel test-neovim test-openresty bench demo demo-fennel demo-native-dependencies dist install uninstall verify-release fennel

help:
	@printf '%s\n' \
	  'Require Lens $(VERSION) targets:' \
	  '  make bootstrap            fetch/cache and build pinned Lua interpreters' \
	  '  make build                produce build/require-lens.lua and launcher' \
	  '  make test                 fast deterministic unit/property/CLI suite' \
	  '  make test-matrix          all acceptance cases on all pinned interpreters' \
	  '  make test-fennel          run the pinned Fennel integration on Lua 5.4' \
	  '  make test-neovim          test adapters on pinned Neovim releases' \
	  '  make test-openresty       build pinned OpenResty and test worker adapter' \
	  '  make bench LUA=...        run bounded Linux performance benchmarks' \
	  '  make demo                 show a native module ABI mismatch' \
	  '  make demo-fennel          run the Fennel searcher/cache demonstration' \
	  '  make demo-native-dependencies show embedded native provider diagnostics' \
	  '  make dist                 Linux tarball, portable ZIP and SHA256SUMS' \
	  '  make install PREFIX=...   install under a caller-owned prefix' \
	  '  make uninstall PREFIX=... remove only files owned by the installation' \
	  '  make verify-release       verify both archives and cold install'

$(CACHE)/.downloads.stamp: tools/fetch.sh Makefile
	@tools/fetch.sh lua-5.3.6.tar.gz https://www.lua.org/ftp/lua-5.3.6.tar.gz $(LUA_5_3_6_SHA) $(CACHE) >/dev/null
	@tools/fetch.sh lua-5.4.8.tar.gz https://www.lua.org/ftp/lua-5.4.8.tar.gz $(LUA_5_4_8_SHA) $(CACHE) >/dev/null
	@tools/fetch.sh lua-5.5.1.tar.gz https://www.lua.org/ftp/lua-5.5.1.tar.gz $(LUA_5_5_1_SHA) $(CACHE) >/dev/null
	@tools/fetch.sh lua-5.1.5.tar.gz https://www.lua.org/ftp/lua-5.1.5.tar.gz $(LUA_5_1_5_SHA) $(CACHE) >/dev/null
	@tools/fetch.sh lua-5.2.4.tar.gz https://www.lua.org/ftp/lua-5.2.4.tar.gz $(LUA_5_2_4_SHA) $(CACHE) >/dev/null
	@tools/fetch.sh LuaJIT-$(LUAJIT_REV).tar.gz https://codeload.github.com/LuaJIT/LuaJIT/tar.gz/$(LUAJIT_REV) $(LUAJIT_SHA) $(CACHE) >/dev/null
	@tools/fetch.sh $(FENNEL_ARCHIVE) https://git.sr.ht/~technomancy/fennel/archive/$(FENNEL_REV).tar.gz $(FENNEL_SHA) $(CACHE) >/dev/null
	@tools/fetch.sh lpeg-1.1.0.tar.gz https://www.inf.puc-rio.br/~roberto/lpeg/lpeg-1.1.0.tar.gz $(LPEG_1_1_0_SHA) $(CACHE) >/dev/null
	@touch $@

bootstrap: $(CACHE)/.downloads.stamp
	@for v in $(LUA_VERSIONS); do \
	  tools/build-lua.sh "$$v" "lua-$$v" || exit 1; \
	done
	@for v in $(LUA_LEGACY); do \
	  tools/build-lua.sh "$$v" "lua-$$v-posix" || exit 1; \
	done
	@tools/build-luajit.sh "$(LUAJIT_REV)" "luajit-2.1"
	@tools/build-lua.sh 5.4.8 lua-5.4.8-int32 '-DLUA_32BITS=1'
	@$(MAKE) fennel
	@printf 'bootstrap complete: pinned sources cached and interpreters built\n'

fennel: $(CACHE)/.downloads.stamp
	@test -x $(DEPS)/lua-5.4.8/bin/lua || { printf 'run "make bootstrap" first (missing Lua 5.4.8)\n' >&2; exit 2; }
	@if [ ! -f "$(FENNEL_DIR)/.require-lens-built" ] || [ "$$(cat "$(FENNEL_DIR)/.require-lens-built")" != "$(FENNEL_REV)" ] || [ ! -f "$(FENNEL_DIR)/fennel.lua" ]; then \
	  set -eu; \
	  mkdir -p "$(FENNEL_DIR)"; \
	  tar -xzf "$(CACHE)/downloads/$(FENNEL_ARCHIVE)" -C "$(FENNEL_DIR)" --strip-components=1; \
	  $(MAKE) -C "$(FENNEL_DIR)" fennel.lua LUA=../lua-5.4.8/bin/lua; \
	  printf '%s\n' '$(FENNEL_REV)' > "$(FENNEL_DIR)/.require-lens-built"; \
	fi
	@test -f "$(FENNEL_DIR)/fennel.lua"

build:
	@tools/bundle.sh

test: build
	@tools/test.sh

test-matrix: build fennel
	@tools/test-matrix.sh

test-fennel: fennel
	@python3 tests/fennel/test_fennel.py --lua $(DEPS)/lua-5.4.8/bin/lua

test-neovim:
	@tools/test-neovim.sh

test-openresty:
	@tools/test-openresty.sh

bench: build
	@test -n "$(LUA)" || { printf 'usage: make bench LUA=/absolute/path/to/lua\n' >&2; exit 2; }
	@python3 tools/benchmark.py --lua "$(LUA)"

demo:
	@examples/lpeg/demo.sh

demo-fennel: fennel
	@python3 tests/fennel/test_fennel.py --lua $(DEPS)/lua-5.4.8/bin/lua --verbose

demo-native-dependencies:
	@examples/native-dependencies/demo.sh

dist: build
	@tools/dist.sh

install:
	@tools/install.sh install "$(PREFIX)"

uninstall:
	@tools/install.sh uninstall "$(PREFIX)"

verify-release: build
	@tools/verify-release.sh
