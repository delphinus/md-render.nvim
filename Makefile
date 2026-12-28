NVIM := nvim --headless -u NONE --noplugin

TEST_FILES := $(sort $(wildcard tests/*_test.lua))

.PHONY: test $(TEST_FILES) lint format check

test: $(TEST_FILES)

$(TEST_FILES):
	$(NVIM) -l $@

# Format Lua sources in place (honors .stylua.toml).
format:
	stylua .

# Local gate: the same two checks as CI (.github/workflows/lint.yml).
lint:
	stylua --check .
	luacheck .

check: lint test
