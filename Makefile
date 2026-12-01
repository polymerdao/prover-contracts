.SILENT:

.PHONY: test
test:
	forge test

# Deep fuzz + invariant campaign. Runs the full suite with cranked run counts; used on every PR
# (Foundry CI workflow) and locally. No separate nightly job needed.
.PHONY: fuzz
fuzz:
	FOUNDRY_FUZZ_RUNS=50000 FOUNDRY_INVARIANT_RUNS=5000 FOUNDRY_INVARIANT_DEPTH=200 forge test -vvv

.PHONY: build-prover
build-prover:
	forge build --force contracts/core/prove_api --sizes --deny warnings

.PHONY: lint
lint:
	forge fmt --check

.PHONY: release
release: build-prover
	./script/package-release.sh
