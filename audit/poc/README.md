# Audit PoC harness

Executable proofs for `audit/MMToken-security-audit.md`. Everything runs against **real compiled
bytecode** from `contracts/MMToken/src/mm/MMToken.sol` (solc 0.8.28, optimizer runs=10, evmVersion
cancun — matching `contracts/MMToken/metadata.json`) executed in a local revm instance. No fork, no
network access at run time.

## Setup

```sh
npm install solc@0.8.28
pip install pyrevm eth-abi eth-utils "eth-hash[pycryptodome]"
node compile.js          # writes artifacts.json
```

## Run

```sh
python3 test_launch.py         # F-1: launchTime seizure + control case
python3 test_reachability.py   # F-1: window exists in both deployment orders; tax-period truncation
python3 test_secondary.py      # C1-C4: falsification of the dismissed candidates
```

## Files

| File | Purpose |
|---|---|
| `compile.js` | Compiles `MMToken.sol` against the vendored OpenZeppelin plus `Mocks.sol`. |
| `Mocks.sol` | `MockPair` (pushes MM out of the pair, as `PancakePair.swap` does) and `MockPriceFeed`. |
| `poc.py` | Minimal chain harness: deploy, ABI-encoded calls, `warp`, custom-error decoding. |
| `test_launch.py` | F-1 exploit and the control case proving the restriction works with an honest `launchTime`. |
| `test_reachability.py` | F-1 reachability in deployment orders A and B; no-repair-path; 540-day truncation. |
| `test_secondary.py` | C1 cost-mass conservation, C2 exempt-sender basis gap, C3 LP-exit gating, C4 dust threshold. |

`MockPair` stands in for `PancakePair` deliberately: F-1 concerns `MMToken`'s own launch-gating logic,
and the mock reproduces the only pair behaviour that matters (MM moving out of a registered pair to a
buyer). The pair-side accounting interaction is analysed separately as candidate C9 in the report.
