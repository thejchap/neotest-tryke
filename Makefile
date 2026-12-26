LUA_LS ?= $(shell command -v lua-language-server 2>/dev/null || echo "$(HOME)/.local/share/nvim/mason/bin/lua-language-server")

.PHONY: test e2e check

test:
	./test/bin/busted

# Drives real neotest against a real tryke. Set TRYKE_COMMAND and TRYKE_PYTHON
# when they are not `tryke` and `python3` on PATH.
e2e:
	./test/bin/busted e2e

check:
	$(LUA_LS) --check lua/ --configpath "$(CURDIR)/.luarc.json" --checklevel=Warning
