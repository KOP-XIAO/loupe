.PHONY: check test check-mod gate release-check

# 唯一检查入口：verifier 与 CI 只调用这个目标。
check: test gate check-mod

test:
	NODE_OPTIONS=--experimental-vm-modules node --test tests/*.test.mjs

gate:
	bash scripts/release-check.sh --ci

# 发版前门禁：干净工作树 + VERSION/CHANGELOG/版本状态（需要打包时直接跑
# scripts/release-check.sh --out DIR）。
release-check:
	bash scripts/release-check.sh

check-mod:
	PATH="$$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$$PATH" herdr-app check mods/loupe