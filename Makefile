ZELLIJ_REPO ?= $(HOME)/dev/zellij

.PHONY: all check fix test perf perf-quick perf-save perf-compare e2e qa proto ios testflight-dryrun testflight site-deploy

all: check test

check:
	cargo check --workspace --all-targets
	cargo clippy --workspace --all-targets -- -D warnings

fix:
	cargo fmt --all
	cargo clippy --workspace --all-targets --fix --allow-dirty

test:
	cargo test --workspace
	tools/test-ios-input.sh

perf:
	tools/perf-harness.rb

perf-quick:
	tools/perf-harness.rb --quick

perf-save:
	tools/perf-harness.rb --save

perf-compare:
	tools/perf-harness.rb --compare
e2e:
	cargo build -p zjm
	tools/e2e-server.sh run

qa:
	tools/qa-harness.sh

proto:
	cp $(ZELLIJ_REPO)/zellij-utils/src/client_server_contract/*.proto proto/
	git -C $(ZELLIJ_REPO) rev-parse HEAD > proto/ZELLIJ_COMMIT

ios:
	tools/build-ios-ffi.sh
	cd ios && xcodegen generate

testflight-dryrun:
	tools/release-testflight.sh

testflight:
	tools/release-testflight.sh --upload

SITE_HOST ?= deploy@foozles-2026.tailf3308.ts.net
SITE_DIR  ?= /home/deploy/muxed.nilcoast.com

site-deploy:
	rsync -a --delete site/ $(SITE_HOST):$(SITE_DIR)/
