# MMToken — Adversarial Protocol Security Audit

**Target:** `contracts/MMToken/src/mm/MMToken.sol` (Solidity 0.8.28, non-upgradeable)
**Supporting deps reviewed:** `contracts/MMToken/src/libraries/FullMath.sol`, vendored OpenZeppelin v5,
`contracts/PancakePair/PancakePair.sol`, `contracts/BEP20USDT/BEP20USDT.sol`
**Criterion:** attacker gain relative to attacker cost, for a low-capital / unprivileged actor.

**Result: 1 qualifying finding.**

---

## 1. System model

MM is a fixed-supply BEP20 (`TOTAL_SUPPLY = 696,969,696,969e18`, minted once to the deployer in the
constructor) that layers a tax and launch-gating policy over OpenZeppelin's `ERC20._update`. It holds
no quote assets of its own and never swaps: **all taxes are skimmed in MM out of the transfer being
made.**

**Where value enters and leaves.** There is exactly one value boundary: the set of registered DEX
pairs (`isPair`). A transfer *from* a registered pair is a buy; a transfer *to* one is a sell.
Everything else is a wallet-to-wallet move. Quote value (USDT) only ever moves inside PancakePair; MM
only re-partitions its own fixed supply. Consequently the "protocol treasury" is the pair of fee
recipients (`nftFeeRecipient`, `operationFeeRecipient`) plus `DEAD_ADDRESS`, and the "protocol-scale"
asset at stake is the launch distribution of MM itself.

**Accounting identity.** For every taxed transfer, the amount debited from `from` must equal
`tax + amountCredited(to)`; `_collectSlippageFee` and `_collectProfitTax` each call
`super._update(from, recipient, fee)` and reduce `remaining`, so `sum(balances) == TOTAL_SUPPLY`
holds unconditionally. The "burn" leg goes to `0x…dEaD`, not `address(0)`, so `totalSupply` is
constant forever. A second, softer identity governs the profit tax: `avgCostPrice[a]` is supposed to
be the weighted-average quote price at which `a`'s current balance was acquired.

**Authority model.** `Ownable`, owner = deployer, set in the constructor (no initializer, no proxy, no
storage-layout risk). Every configuration setter — fee rates and shares, recipients, the pair
registry, fee exemptions, tiers, the whitelist, the price feed, the profit tax — is `onlyOwner`.

The one exception, and the whole subject of this audit's finding, is **`launchTime`**. It is
*write-once* and it is writable **by anybody**, from inside the transfer hook:

```solidity
if (launchTime == 0 && isSell && from != address(0)) {
    launchTime = block.timestamp;
    emit LaunchTimeUpdated(block.timestamp);
}
```

`launchTime` is the origin for both time-based policies: the anti-snipe window
`[launchTime, launchTime + restrictionPeriod)` and the 540-day `slippageFeeActive()` period. Once
non-zero, `setLaunchTime` reverts `AlreadyLaunched()` permanently.

---

## 2. Invariants

| # | Invariant |
|---|---|
| I1 | `sum(balances) == TOTAL_SUPPLY` at all times; no path mints or destroys MM after construction. |
| I2 | Every taxed transfer satisfies `debit(from) == tax + credit(to)`; total tax never exceeds `value`. |
| I3 | `launchTime` equals the moment trading genuinely opens, and only the owner or the genuine first liquidity inflow may establish it. |
| I4 | During the restriction window, only an address with an *opened* whitelist tier may receive MM from a registered pair, and never more than `tierConfigs[tier].buyCap` cumulatively. |
| I5 | No non-exempt address can buy before launch. |
| I6 | The slippage tax is charged on every non-exempt buy/sell for exactly `SLIPPAGE_FEE_DURATION` from real launch. |
| I7 | `avgCostPrice[a]` never exceeds the highest price actually paid for `a`'s holdings; it cannot be inflated without paying it. |
| I8 | Profit tax on a sell ≈ `profitTaxBps ×` realised gain; it cannot be zeroed while a real gain exists. |
| I9 | Only the owner may change rates, shares, recipients, the pair registry, exemptions, tiers, the whitelist, or the price feed. |
| I10 | No external call made during `_update` can re-enter and observe or corrupt half-applied state. |

Reachable states breaking I1, I2, I9, I10 — none found. I7 holds (proved numerically, §5 C1). I3 is
broken by an unprivileged, zero-capital actor, and breaking it cascades into I4, I5 and I6. That is
the finding.

---

## 3. Triage

Value and authority concentrate in exactly three places, and depth went there:

1. `_update` (L370–420) — the single chokepoint every unit of MM passes through; the only place
   unprivileged callers write protocol state (`launchTime`, `restrictedBought`, `avgCostPrice`).
2. `_enforceBuyLimit` (L424–444) — the sole gate on who may acquire MM at launch price.
3. `_collectSlippageFee` / `_collectProfitTax` / `_accrueCost` (L447–503) — the tax arithmetic that
   decides how much of each trade is skimmed.

The complete set of protocol state writable without `onlyOwner` is four items: `launchTime` (L380),
`restrictedBought` (L443), `avgCostPrice` (L502), and balances via `super._update`. Each was traced
to a conclusion; three are conserved or griefing-only (§5), one is the finding.

---

## 4. Finding

### F-1 — Anyone can permanently seize `launchTime` with a zero-value transfer, irreversibly disabling the anti-snipe whitelist

- **Bug class:** unauthenticated write-once state initialisation / missing authorisation on a
  privileged state transition (access control). *Class named after the analysis, not used to drive it.*
- **Severity:** High
- **Confidence:** High — executable PoC against compiled bytecode, with a control case.

#### Root cause

`contracts/MMToken/src/mm/MMToken.sol:379-382`, in `_update`:

```solidity
if (launchTime == 0 && isSell && from != address(0)) {
    launchTime = block.timestamp;
    emit LaunchTimeUpdated(block.timestamp);
}
```

where `isSell` is `isPair[to]` (L372). The guard requires only that (a) `launchTime` is still 0,
(b) the destination is a registered pair, and (c) the sender is not `address(0)`. It does **not**
require that the caller be authorised, that the caller be the exempt liquidity provider, or that
**any MM actually move**.

The security assumption is stated in the code's own comment at L374-378:

> *"the first inflow of MM into a registered pair IS the initial liquidity add — before launch only
> exempt holders own MM, so nobody else can move it into a pair."*

That assumption is false, for two independent reasons:

1. **A zero-value transfer needs no MM at all.** OZ v5 `ERC20._update`
   (`lib/openzeppelin-contracts/contracts/token/ERC20/ERC20.sol:181`) reverts only when
   `fromBalance < value`; with `value == 0` and `fromBalance == 0` the check passes. So
   `mm.transfer(pair, 0)` from a brand-new address with zero MM and zero capital reaches L379 and
   stamps `launchTime`. Nothing downstream stops it either: `_enforceBuyLimit` is only called for
   buys (L392), and both tax helpers no-op on a zero amount (L452, L481).
2. Even for value-bearing transfers the premise fails — the deployer is exempt and wallet-to-wallet
   transfers are never gated, so pre-launch distribution to presale participants puts MM in
   non-exempt hands, any one of which can also stamp.

This violates **I3**. Because `launchTime` is the origin of both time policies and is immutable once
set, the break cascades into **I4** (the tier cap ceases to bind), **I5** (`launched()` becomes true
before liquidity exists) and **I6** (the 540-day tax period is truncated).

#### Attack flow

1. Owner deploys MM, then calls `setTiers(...)` (e.g. two contiguous phases, 3 d / 4 d, caps 1,000,000
   and 500,000 MM → `restrictionPeriod = 7 days`), whitelists contributors, and registers the pool:
   `setPair(pair, true)`. Liquidity is not added yet — the pair must be registered *first* for the
   documented auto-stamp to fire on the liquidity add.
2. **Attacker**, holding zero MM and zero BNB beyond gas, calls `mm.transfer(pair, 0)`.
   `launchTime = block.timestamp`.
3. `setLaunchTime` now reverts `AlreadyLaunched()` forever. The owner has no repair path.
4. Attacker waits `> restrictionPeriod` (7 days). No liquidity exists, so no legitimate contributor
   has been able to buy anything during "their" window.
5. Owner adds the real initial liquidity and opens trading. `buyRestrictionActive()` is already
   `false`.
6. Attacker (and any number of Sybil addresses, none whitelisted) buys without limit at the launch
   price. `_enforceBuyLimit` returns at L430 (`elapsed >= restrictionPeriod`) before ever reading
   `whitelistTier`.

#### Proof

`audit/poc/` reproduces this end-to-end on compiled bytecode (pyrevm + solc 0.8.28, optimizer
runs=10, cancun — matching `metadata.json`). Verbatim output of `test_launch.py`:

```
=== Owner sets up the anti-snipe launch exactly as documented ===
  setTiers -> restrictionPeriod = 7 days
  whitelisted 0x55555555... as tier 1
  setPair -> isPair[pair] = True;  launchTime = 0 (not launched yet, no liquidity)

=== ATTACK: attacker holds ZERO MM and ZERO capital ===
  attacker MM balance = 0
  attacker calls mm.transfer(pair, 0)  -> success = True
  launchTime = 1760000000  (block.timestamp = 1760000000)  launched() = True

=== Owner can never fix it: launchTime is write-once ===
  owner setLaunchTime(now+30d) -> success = False  revert = AlreadyLaunched()

=== Attacker waits out the 7-day restriction window (no liquidity exists yet) ===
  t = launch + 8 days -> buyRestrictionActive() = False

=== NOW the owner adds the real initial liquidity and opens trading ===
  pair MM reserve = 10,000,000 MM

=== Non-whitelisted attacker buys at launch - anti-snipe is GONE ===
  attacker whitelistTier = 0 (NOT whitelisted)
  buy 5,000,000 MM -> success = True
  attacker MM balance = 4,651,550 MM  (tier-1 cap was 1,000,000 MM)

=== Control: same launch WITHOUT the attacker's 0-value transfer ===
  launchTime stamped by the liquidity add = 1760691200; buyRestrictionActive() = True
  attacker buy -> success = False  revert = NotWhitelisted()
```

The control case is the falsification test: with an honest `launchTime`, the identical purchase
reverts `NotWhitelisted()`. The only difference between the two runs is one zero-value transfer.

**Numeric trace.** Attacker acquires 5,000,000 MM gross → 4,651,550 MM net after the 6.969% slippage
tax, against a tier-1 per-address cap of 1,000,000 MM: **4.65× the cap from a single unprivileged
address**, and unbounded across Sybils since the gate is skipped entirely rather than counted. In the
control run the same address receives 0.

**Truncation of the tax period** (`test_reachability.py`): seizure at `t0`, real launch at `t0 + 90d`;
at `t0 + 540d` `slippageFeeActive()` is already `false` — the tax ran 450 days of real trading
instead of 540, and the 90 lost days are unrecoverable. The loss equals the pre-launch gap, whatever
it happens to be.

#### Preconditions & capital

- **Required state:** `isPair[somePair] == true` and `launchTime == 0` — i.e. any moment between the
  first `setPair` and the establishment of `launchTime`.
- **Attacker-reachable, and not admin error.** `test_reachability.py` shows the window exists in both
  plausible deployment orders:
  - *Order A* (what the contract documents — `setPair` then add liquidity): the auto-stamp can only
    fire on the liquidity add if the pair is already registered, so registration **must** precede it.
    In practice the gap also spans `setTiers`, `batchSetWhitelistTier` over the contributor list,
    `setFeeRecipients` and `setPriceFeed` — minutes to days.
  - *Order B* (liquidity first, then `setPair`): the liquidity add does not stamp (`isPair` was
    false), so `launched()` stays false and **all buys revert `NotLaunched()`** until the owner calls
    `setLaunchTime` — a separate transaction, so a ≥1-block gap is unavoidable. BSC blocks are ~3 s.
- **Capital:** zero. No MM, no token approval, no liquidity, no flash loan. One `transfer` call,
  ~51k gas ≈ a fraction of a cent on BSC.

#### Disproportionality

- **Cost:** one transaction's gas (~$0.01). Independent of the attacker's position — the attacker has
  no position.
- **Gain:** the per-address tier cap stops binding for *every* address, so the entire initial
  liquidity is purchasable at the opening price by unwhitelisted snipers instead of being rationed
  across whitelisted contributors. In the PoC that is 4.65× one address's cap and unbounded across
  Sybils. Plus up to the whole pre-launch delay removed from the 540-day tax stream.
- **Explicitly not proportional to the attacker's own position.** The purchased quantity is bounded
  only by pool depth, and the attacker contributes nothing to obtain the right — the *removal of the
  cap* is what costs zero, and it is total and permanent rather than scaled. The attacker need not
  even be the beneficiary: one address spending a cent destroys the mechanism for the whole market,
  and a competing sniper gets the same benefit for free.
- **Major-loss scale:** yes for the launch distribution. The anti-snipe tier system is the protocol's
  only defence over its highest-value event, and there is no recovery: `launchTime` is immutable, and
  the only way to re-activate a window (§5 output) is a `restrictionPeriod` long enough to outlive the
  seizure gap, which gates *all* buying for that entire period. Not rated Critical because MM
  custodies no quote assets — no pool or treasury is drained directly.

#### Why existing protections fail

- `setLaunchTime`'s `if (launchTime != 0) revert AlreadyLaunched();` (L274) is designed to protect
  `launchTime` from being *moved*. It has no notion of *who* set it, so it converts the attacker's
  write into a permanent one and locks the owner out.
- The `isFeeExempt` short-circuit (L385) that would have skipped an attacker's transfer is placed
  **after** the stamp — deliberately, so the exempt LP provider still triggers it (L376). That
  ordering is exactly what exposes the stamp to unprivileged callers.
- `_enforceBuyLimit` guards buys only (L392); a sell-direction transfer never reaches it.
- Both tax helpers return early on zero (L452, L481), so a zero-value transfer costs nothing and
  emits no fee event — the stamp is the only side effect. The `LaunchTimeUpdated` event fires, but by
  then the state is already unrecoverable.

#### Fix

Minimal change — require the stamping transfer to be a genuine liquidity add by an exempt provider
carrying real value:

```solidity
if (launchTime == 0 && isSell && from != address(0) && value > 0 && isFeeExempt[from]) {
    launchTime = block.timestamp;
    emit LaunchTimeUpdated(block.timestamp);
}
```

`value > 0` kills the zero-capital variant; `isFeeExempt[from]` restores the assumption the comment
already relies on, so a pre-launch presale recipient cannot stamp either. Note this makes the exempt
check precede the stamp in spirit while keeping the stamp before the short-circuit `return`.

Belt-and-braces, and preferable: drop the auto-detect and make `setLaunchTime` the only writer,
called in the same transaction as the liquidity add. Failing that, allow the owner to correct
`launchTime` while `block.timestamp < launchTime + restrictionPeriod` so a bad stamp is recoverable.

---

## 5. Coverage — material candidates considered and dismissed

Each was carried through arithmetic or an executed test before being dropped. `audit/poc/test_secondary.py`
contains the runs referenced below.

| Candidate | Disposition |
|---|---|
| **C1** `avgCostPrice` inflation by shuffling MM between owned wallets to escape the profit tax | **Mitigated by the maths.** Cost mass `Σ balance×avgCost` is exactly conserved by `_accrueCost`: a transfer of `v` from F to T moves precisely `v×c_F`. Measured drift over 6 round-trips: `-0.000000%`; neither wallet ever exceeds the highest price actually paid. |
| **C2** Transfers from a fee-exempt sender skip `_accrueCost`, so a 1-wei high-price buy plus an exempt airdrop yields a large balance with an untouched high basis and zero profit tax | **Real gap, fails the gate.** Confirmed executable (avgCost stays 0.002 after receiving 10,000,000 MM; the subsequent sell pays slippage only). But it needs an exempt sender, i.e. an owner action, and the avoided tax is bounded by the attacker's own holdings — profit proportional to stake. Worth fixing as correctness (it also over-taxes honest airdrop recipients, whose basis stays 0 → 100% "profit"). |
| **C3** LP exit is treated as a buy: `pair.burn` → `_update(pair, lp, amt)` → `isBuy` → gated and taxed | **Real defect, no attacker gain.** Confirmed: in-window exit by a non-whitelisted LP reverts `NotWhitelisted()`; post-window 100 MM exit returns 93.031 MM. Whitelisted LPs also burn their `restrictedBought` cap on exit. Pure griefing/LP leak — the skim goes to protocol recipients, not an attacker. |
| **C4** Rounding: split trades below the tax threshold | **Not viable.** `tax = amount*6969/100000` is 0 only for `amount ≤ 14 wei` (measured: 14 wei → 0 tax, 15 wei → 1 wei). Evading 6.969% on 1 MM needs ~7.1e16 transactions. |
| **C5** Sell-tax evasion via an unregistered pool (`isPair` is a manual registry) | **Profit proportional to stake** — saves 6.969% of the attacker's own volume, nothing more. Design limitation of manual registration. |
| **C6** Buy-cap bypass via Sybil addresses or a second pool during the window | **Unreachable.** `whitelistTier` and `isPair` are `onlyOwner`; `restrictedBought` is per-address and global across pools. MM reaching an unregistered pool must first pass a capped whitelisted buy, so the aggregate cap still binds. |
| **C7** Cost-basis inflation via pool-price manipulation before a 1-wei buy | **Out of scope** (temporary spot-price manipulation) and explicitly acknowledged at L34-35. Arithmetically it also needs `p ≳ 1e39` (≈1e21 USDT/MM) to dominate a 1e24-wei balance. |
| **C8** Reentrancy through `priceFeed.getPoolPrice()` mid-`_update` (called at L416 and L474, between partial `super._update` calls) | **Mitigated.** `IMMPriceFeed.getPoolPrice()` is declared `view`, so Solidity emits `STATICCALL` — no state mutation, no re-entry. No other external call exists in `_update`. |
| **C9** Breaking PancakePair's `K` invariant with the transfer tax | **Mitigated by V2's design.** On a buy the tax is debited from the pair, so its MM balance falls by exactly `amount0Out` and `amountIn = balance - (reserve - amountOut)` stays correct; on a sell the pair re-reads `balanceOf` after the transfer and sees the net input. Both `swap` and `burn` recompute balances post-transfer. |
| **C10** Supply inflation / accounting break in the two-stage tax skim | **Mitigated.** `tax + remaining == value`, all legs via `super._update`; the burn leg goes to `0x…dEaD` so `totalSupply` is constant. I1 and I2 hold. |
| **C11** Dragging a victim's `avgCostPrice` to 0 (or burning their `restrictedBought` cap via `pair.swap`/`skim` to them) to inflate their tax | **No attacker gain.** Requires sending the victim real MM worth more than their tax delta, and the tax accrues to the protocol's recipients, not the attacker. Negative-ROI griefing. |
| **C12** `_accrueCost` overflow (`prevBal * avgCostPrice`) as a transfer DoS | **Unreachable at realistic prices.** Needs `avgCost > 1.66e47` against a full-supply balance; bounded by observed pool price. Reduces to C7. |
| **C13** Owner-side abuse: `profitTaxBps` up to 100% of BPS combined with `avgCostPrice == 0` (holders who acquired MM before `setPriceFeed`, or from an exempt sender) confiscates entire sells | **Privileged, out of the audit's threat model.** Flagged as centralisation risk, not an unprivileged attack. `MAX_SLIPPAGE_FEE` caps slippage at 10%; the profit tax has no equivalent economic cap. |
| **C14** Ownership seizure / uninitialised authority | **None.** Stock OZ `Ownable`, owner set in the constructor, non-upgradeable, no initializer, no `delegatecall`, no assembly outside stock `FullMath`/OZ utils. All 14 setters are `onlyOwner` (verified exhaustively). Vendored OZ v5 and `FullMath` are unmodified; `PancakePair`/`BEP20USDT` are the canonical BSC deployments. |
| **C15** MM sent to `address(this)` is unrecoverable (exempt, and no sweep function exists) | **Locked-funds nit, no attacker gain.** |

---

## 6. Assumptions & limitations

- **`MMPriceFeed` is not in this repository** — only the `IMMPriceFeed` interface. I assumed
  `getPoolPrice()` returns quote-per-MM scaled by 1e18, is genuinely `view` (which the interface
  declares, and which is what makes C8 unreachable), and reads the pair's stored reserves. If the
  deployed feed is **non-`view`**, C8 reopens as a live reentrancy path into a half-applied
  `_update`, and would need re-analysis. If it reads `balanceOf(pair)` rather than `getReserves()`,
  buy-side cost basis is recorded against a reserve already reduced by the slippage tax — a small
  systematic skew, not an exploit. If it can revert (e.g. division by a zero MM reserve), every buy
  and sell reverts; PancakePair's locked `MINIMUM_LIQUIDITY` keeps reserves non-zero, so I judged
  this unreachable, but I could not verify it against the real feed.
- **Quote-token decimals.** `BEP20USDT` here has `_decimals = 18`, so no decimal-scaling mismatch
  arises in the 1e18-scaled price. A feed against a 6-decimal quote token would misprice cost basis
  by 1e12; that would change C2's and C7's magnitudes but creates no new finding on its own.
- **One `priceFeed` for many registered pairs.** `isPair` supports multiple pools but there is a
  single feed. Cost basis and profit tax on pool B are computed from pool A's price. I traced this and
  it stays unit-consistent (basis is always denominated in the feed's quote asset); divergence
  reduces to C7.
- **Deployment ordering** is inferred from the contract's own comments (L99-102, L269-272, L374-378)
  rather than observed on-chain. F-1's reachability does not depend on the choice: §4 demonstrates the
  window in both orders. It would only close if `setPair` and the liquidity add (or `setLaunchTime`)
  were executed atomically from a bespoke deployer contract, which nothing in the repository suggests.
- **Not traced:** the fee-recipient contracts behind `nftFeeRecipient` / `operationFeeRecipient` (out
  of repository — they receive MM but are not part of this codebase), and the off-chain process that
  produces the tier whitelist.

---

## 7. Calibration note

One finding, rated High/High. Severity comes strictly from the disproportionality scale: zero attacker
capital, permanent and unrecoverable, defeats the protocol's only defence over its highest-value
event — but no direct drain of pooled quote assets, which is why it is not Critical. Confidence is
High because both the exploit and its control case execute against compiled bytecode. C2 and C3 are
genuine defects and are recommended fixes, but they are reported here as coverage rather than as
findings because neither yields an attacker gain that is disproportionate to the attacker's own
position — the bar was not lowered to increase the count.
