.PHONY: build test test-tools test-pr_links test-pr_links-live test-pr_links-contract fmt fmt-check lint check install install-pr_links uninstall clean

# Skills are markdown and need no build. Some of them drive a small CLI;
# those live in rust/ and land on PATH via `make install`.
#
# Binaries are invoked by name, never by plugin-relative path: a plugin's
# install directory is stamped with its version, so a path that works today
# breaks on the next update. A symlink on PATH survives.
CLAUDE_BIN_DIR ?= $(HOME)/.claude/bin

# **Symlink from a checkout we own; copy out of one Claude Code owns.**
# /statusbar-install runs this from the marketplace clone, and
# `claude plugin marketplace update` REPLACES that clone wholesale — taking
# rust/target and plugins/code/bin with it and leaving every symlink pointing
# at nothing, which is how an installed binary silently disappears after an
# upgrade. A copy survives the wipe; a symlink into a dev checkout keeps the
# property worth having, which is that `make build` alone puts a new binary
# live.
VOLATILE := $(findstring $(HOME)/.claude/plugins/marketplaces/,$(CURDIR))

# $(call install_bin,<path under CURDIR>,<installed name>)
define install_bin
@if [ -n "$(VOLATILE)" ]; then \
    rm -f "$(CLAUDE_BIN_DIR)/$(2)"; \
    cp "$(CURDIR)/$(1)" "$(CLAUDE_BIN_DIR)/$(2)"; \
    printf 'copied %-11s (from a clone Claude Code replaces)\n' "$(2)"; \
else \
    ln -sf "$(CURDIR)/$(1)" "$(CLAUDE_BIN_DIR)/$(2)"; \
    printf 'linked %-11s -> %s\n' "$(2)" "$(1)"; \
fi
endef

build:
	cd rust && cargo build --release --workspace

test:
	cd rust && cargo test --workspace
	bash script/find-gem-test.sh
	bash script/code-gc-test.sh
	bash script/install-test.sh
	bash script/pr_links-test.sh
	$(MAKE) test-tools
	claude plugin test plugins/quiet-mode

test-tools:
	ruby -w test/tools/test_dpep_tools.rb

test-pr_links:
	bash script/pr_links-test.sh

# Not in `check`: clones public repos and expects a recent trekr. Run before releasing pr_links.
test-pr_links-live:
	bash script/pr_links-test.sh --live

# The live tests that clone nothing: what pr_links reads of trekr and rq is still what they say.
test-pr_links-contract:
	bash script/pr_links-test.sh --live -n '/^PrLinks(Contract|Symbols)Test#/'

fmt:
	cd rust && cargo fmt --all

fmt-check:
	cd rust && cargo fmt --all --check

lint:
	cd rust && cargo clippy --all-targets --workspace -- -D warnings

# The gate. Run before pushing.
check: fmt-check lint test

# pr_links is a script and its lib/, so a copy is a directory with a link to the script in it.
install-pr_links:
	@mkdir -p "$(CLAUDE_BIN_DIR)"
	@rm -rf "$(CLAUDE_BIN_DIR)/.pr_links"
	@if [ -n "$(VOLATILE)" ]; then \
	    mkdir -p "$(CLAUDE_BIN_DIR)/.pr_links/bin" && \
	    cp "$(CURDIR)/plugins/code/bin/pr_links" "$(CLAUDE_BIN_DIR)/.pr_links/bin/" && \
	    cp -R "$(CURDIR)/plugins/code/lib" "$(CLAUDE_BIN_DIR)/.pr_links/" && \
	    ln -sf .pr_links/bin/pr_links "$(CLAUDE_BIN_DIR)/pr_links" && \
	    printf 'copied %-11s (from a clone Claude Code replaces)\n' pr_links; \
	else \
	    ln -sf "$(CURDIR)/plugins/code/bin/pr_links" "$(CLAUDE_BIN_DIR)/pr_links" && \
	    printf 'linked %-11s -> %s\n' pr_links plugins/code/bin/pr_links; \
	fi

install: build install-pr_links
	@mkdir -p $(CLAUDE_BIN_DIR)
	$(call install_bin,rust/target/release/find-skill,find-skill)
	$(call install_bin,rust/target/release/statusbar,statusbar)
	$(call install_bin,plugins/code/bin/find-gem,find-gem)
	$(call install_bin,plugins/code/bin/code-gc,code-gc)
	@command -v find-skill >/dev/null 2>&1 || { \
	    echo ""; \
	    echo "  ⚠️  $(CLAUDE_BIN_DIR) is not on PATH — add to your shell rc:"; \
	    echo "      export PATH=\"$(CLAUDE_BIN_DIR):\$$PATH\""; \
	}

uninstall:
	@rm -f $(CLAUDE_BIN_DIR)/find-skill $(CLAUDE_BIN_DIR)/find-gem $(CLAUDE_BIN_DIR)/code-gc $(CLAUDE_BIN_DIR)/pr_links $(CLAUDE_BIN_DIR)/statusbar
	@echo "unlinked find-skill / find-gem / code-gc / pr_links / statusbar"

clean: uninstall
	cd rust && cargo clean
