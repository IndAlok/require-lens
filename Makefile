# Require Lens build. Runtime needs a stock Lua plus GNU coreutils/binutils;
# the build additionally needs Make, a C toolchain, curl, tar and sha256sum.
SHELL := /bin/sh
.DEFAULT_GOAL := help

VERSION := $(shell cat VERSION 2>/dev/null || echo 1.0.0)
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
LPEG_1_1_0_SHA := 4b155d67d2246c1ffa7ad7bc466c1ea899bbc40fef0257cc9c03cecbaed4352a

.PHONY: help bootstrap build test test-matrix demo dist install uninstall verify-release

help:
	@printf '%s\n' \
	  'Require Lens $(VERSION) targets:' \
	  '  make bootstrap            fetch/cache and build pinned Lua interpreters' \
	  '  make build                produce build/require-lens.lua and launcher' \
	  '  make test                 fast deterministic unit/property/CLI suite' \
	  '  make test-matrix          all acceptance cases on all pinned interpreters' \
	  '  make demo                 show a native module ABI mismatch' \
	  '  make dist                 versioned tarball and SHA256SUMS' \
	  '  make install PREFIX=...   install under a caller-owned prefix' \
	  '  make uninstall PREFIX=... remove only files owned by the installation' \
	  '  make verify-release       unpack, install and smoke test from the tarball'

$(CACHE)/.downloads.stamp: tools/fetch.sh
	@tools/fetch.sh lua-5.3.6.tar.gz https://www.lua.org/ftp/lua-5.3.6.tar.gz $(LUA_5_3_6_SHA) $(CACHE) >/dev/null
	@tools/fetch.sh lua-5.4.8.tar.gz https://www.lua.org/ftp/lua-5.4.8.tar.gz $(LUA_5_4_8_SHA) $(CACHE) >/dev/null
	@tools/fetch.sh lua-5.5.1.tar.gz https://www.lua.org/ftp/lua-5.5.1.tar.gz $(LUA_5_5_1_SHA) $(CACHE) >/dev/null
	@tools/fetch.sh lua-5.1.5.tar.gz https://www.lua.org/ftp/lua-5.1.5.tar.gz $(LUA_5_1_5_SHA) $(CACHE) >/dev/null
	@tools/fetch.sh lua-5.2.4.tar.gz https://www.lua.org/ftp/lua-5.2.4.tar.gz $(LUA_5_2_4_SHA) $(CACHE) >/dev/null
	@tools/fetch.sh lpeg-1.1.0.tar.gz https://www.inf.puc-rio.br/~roberto/lpeg/lpeg-1.1.0.tar.gz $(LPEG_1_1_0_SHA) $(CACHE) >/dev/null
	@touch $@

bootstrap: $(CACHE)/.downloads.stamp
	@for v in $(LUA_VERSIONS) $(LUA_LEGACY); do \
	  tools/build-lua.sh "$$v" "lua-$$v" || exit 1; \
	done
	@tools/build-lua.sh 5.4.8 lua-5.4.8-int32 '-DLUA_32BITS=1'
	@printf 'bootstrap complete: pinned sources cached and interpreters built\n'

build:
	@tools/bundle.sh

test: build
	@tools/test.sh

test-matrix: build
	@tools/test-matrix.sh

demo:
	@examples/lpeg/demo.sh

dist: build
	@tools/dist.sh

install:
	@tools/install.sh install "$(PREFIX)"

uninstall:
	@tools/install.sh uninstall "$(PREFIX)"

verify-release: build
	@tools/verify-release.sh
