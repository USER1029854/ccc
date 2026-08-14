# F-1 — Unprivileged, permanent seizure of `MMToken.launchTime`

**Severity:** High · **Confidence:** High (confirmed executably against compiled bytecode)

## The defect

`MMToken._update` (`contracts/MMToken/src/mm/MMToken.sol:379`) stamps the launch on
*any* transfer whose destination is a registered pair, before the exempt/balance
short-circuit and gated only by `isSell && from != address(0)`:

```solidity
if (launchTime == 0 && isSell && from != address(0)) {
    launchTime = block.timestamp;
    emit LaunchTimeUpdated(block.timestamp);
}
```

There is no authorisation, no value floor, and no balance floor. OpenZeppelin v5
`_update` reverts only when `fromBalance < value`, so `value == 0` from a
zero-balance wallet passes. The comment at L374–378 assumes "before launch only
exempt holders own MM, so nobody else can move it into a pair" — but a **zero-value
transfer moves no MM at all**, so that assumption does not hold.

`launchTime` is write-once (`setLaunchTime` reverts `AlreadyLaunched()` once set), so
the seizure is **permanent and unrecoverable without redeploying**.

## Precondition

A pair is registered (`setPair`) while `launchTime` is still `0`. This window exists
in both plausible deployment orders (register-then-seed, or seed-then-register), so it
is not merely operator error.

## Impact (proven, not argued — see `poc.py`)

Starting the clock before real liquidity exists lets the anti-snipe restriction window
`[launchTime, launchTime + restrictionPeriod)` expire while there is nothing to buy. At
the real launch, `_enforceBuyLimit` hits `elapsed >= restrictionPeriod` and returns
before ever reading `whitelistTier` — the per-address cap and the tiered whitelist are
disabled **for every address**. It also truncates the 540-day slippage-tax auto-stop by
the whole pre-launch gap.

## Executable confirmation

`poc.py` deploys the actual compiled bytecode (solc 0.8.28, optimizer runs=10, cancun)
into a `revm` EVM and runs two scenarios:

| Scenario | Action | Result |
|---|---|---|
| **Control** | honest LP add stamps `launchTime`; non-whitelisted buy inside the window | reverts `NotWhitelisted()`, attacker holds **0 MM** |
| **Exploit** | unfunded, unprivileged EOA sends `transfer(pair, 0)` | succeeds in **~60k gas**, seizes `launchTime`; `setLaunchTime` then reverts `AlreadyLaunched()`; after the window elapses a non-whitelisted buyer takes **4,651,550 MM** against a **1,000,000 MM** cap (**4.65×**) |

Cost to the attacker: ~60k gas (cents on BSC) and **zero capital**.

## Live on-chain status (read 2026-08-14, BSC mainnet)

Verified against the deployed contract (`live.py`, keyless public RPC):

- **MMToken** `0xd9D3dAd2EfeD7eE99F1363FAC549f5E476F19A5a` (喵喵币), pair
  `0x6f6A6eAbBf07af11EA58Ba523cF74618F45FD190` (MM/USDT), `isPair(pair) == true`.
- `launchTime() == 1785329248` — **already launched** on 2026-07-29 12:47:28 UTC
  (~16 days ago). `launched() == true`, `buyRestrictionActive() == false`.
- Because `launchTime` is write-once, **F-1 is no longer exploitable on this
  deployment** — the `AlreadyLaunched()` guard holds. Today's residual F-1 risk here
  is **zero**.
- **Severity re-frame for this deployment:** `restrictionPeriod() == 60` seconds with
  `tierCount() == 1`. The anti-snipe window this token actually shipped was only 60
  seconds, so the real-world value F-1 could ever have removed here was marginal — a
  ~60-second head start, not a long protected window. (The generic High rating above
  still stands for the *code pattern* / any future redeploy with a meaningful window.)
- **No griefing at launch:** the two BSC blocks whose timestamp equals `launchTime`
  contain no direct `transfer` call to MMToken, so a zero-value seizure did **not**
  stamp the launch. The launch was honest (owner pre-schedule via `setLaunchTime`, or an
  LP-add routed through the DEX). F-1 was not exercised.

## Fix

Move the launch stamp behind the same trust boundary as the rest of the hook — require
`value > 0` (and ideally that `from` is fee-exempt, matching the "LP provider is exempt"
assumption the comment already relies on):

```solidity
if (launchTime == 0 && isSell && from != address(0) && value > 0 && isFeeExempt[from]) {
    launchTime = block.timestamp;
    emit LaunchTimeUpdated(block.timestamp);
}
```

## Reproduce

```bash
pip install pyrevm py-solc-x eth-abi eth-utils "eth-hash[pycryptodome]"
python -c "import solcx; solcx.install_solc('0.8.28')"
cd poc && python poc.py
```
