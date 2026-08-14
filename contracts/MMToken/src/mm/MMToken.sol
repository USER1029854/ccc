// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {FullMath} from "../libraries/FullMath.sol";

interface IMMPriceFeed {
    /// @notice Live pool price: quote tokens per MM, scaled by 1e18.
    function getPoolPrice() external view returns (uint256);
}

/**
 * @title MMToken
 * @notice The MM ERC20 (with EIP-2612 permit): two taxes, a fee whitelist and a tiered post-launch
 *         buy restriction (non-upgradeable).
 *
 * @dev Taxes (both paid IN MM, distributed to recipients as MM — never swapped):
 *
 *      1. SLIPPAGE TAX (trade tax) — configurable separately for buys and sells, default 6.969%
 *         each. The collected tax is split across NFT / operation / burn using its own shares
 *         (default 28.7/28.7/42.6, Owner-configurable via {setSlippageTaxShares}).
 *         Detected against the registered DEX pairs (MULTIPLE pools supported). Rates are
 *         Owner-configurable. AUTO-STOPS {SLIPPAGE_FEE_DURATION} after {launchTime}
 *         (the "18 months then off" rule) — no manual action needed.
 *
 *      2. PROFIT TAX — charged on sells only, on the realised GAIN over the seller's average buy
 *         cost (split across NFT / operation / burn, default 20/60/20, Owner-configurable via
 *         {setProfitTaxShares}). Each buy records cost at the live
 *         {priceFeed} pool price; wallet transfers carry the cost over (receiver inherits the
 *         sender's average). A sell taxes grossSell * (p - c)/p at `profitTaxBps` where p = live
 *         price, c = avg cost; no gain (p <= c) -> no tax. Owner-configurable, off by default,
 *         and enabling requires a {priceFeed}. (Uses the LIVE pool price, which a same-block
 *         swap can move — a known trade-off of price-at-trade taxing.)
 *
 *      Whitelists:
 *        - FEE-EXEMPT ({isFeeExempt}): trades with no slippage (and no profit tax).
 *        - TIER WHITELIST ({whitelistTier}): an anti-snipe BUY restriction over the window
 *          [{launchTime}, launchTime + {restrictionPeriod}). Buying before launch is blocked; inside
 *          the window only tiers whose {TierConfig.startOffset} has elapsed may buy — CUMULATIVE, so
 *          a higher-priority tier opens earlier and stays open through later phases — each capped per
 *          address and STILL charged the slippage tax; after the window anyone may buy. Tiers are
 *          named by the product (A = Contributor, B = Pioneer, C, ...), configured IN ORDER as
 *          CONTIGUOUS phases via {setTiers} (each phase's duration; offsets/window computed) and
 *          assigned by the Owner. SELLING is never restricted.
 */
contract MMToken is ERC20, ERC20Permit, Ownable {
    /// @notice Fixed total supply: 696,969,696,969 MM (18 decimals).
    uint256 public constant TOTAL_SUPPLY = 696_969_696_969 * 1e18;
    address public constant DEAD_ADDRESS = 0x000000000000000000000000000000000000dEaD;

    /// @notice Denominator for the slippage tax (1e5 so 6.969% is exact = 6969/100000).
    uint256 public constant FEE_DENOMINATOR = 100_000;
    /// @notice Denominator for the profit-tax rate and distribution shares.
    uint256 public constant BPS = 10_000;
    /// @notice Upper bound for the total slippage tax the Owner may set (10%).
    uint256 public constant MAX_SLIPPAGE_FEE = 10_000;

    /// @notice Default slippage tax rate (of {FEE_DENOMINATOR}) for buys and sells: 6.969%.
    uint256 public constant DEFAULT_SLIPPAGE_FEE = 6_969;

    /// @notice Default slippage-tax split: 28.7% NFT / 28.7% operation / 42.6% burn.
    uint256 public constant DEFAULT_SLIPPAGE_NFT_SHARE = 2_870;
    uint256 public constant DEFAULT_SLIPPAGE_OPERATION_SHARE = 2_870;
    uint256 public constant DEFAULT_SLIPPAGE_BURN_SHARE = 4_260;

    /// @notice Default profit-tax split: 20% NFT / 60% operation / 20% burn.
    uint256 public constant DEFAULT_PROFIT_NFT_SHARE = 2_000;
    uint256 public constant DEFAULT_PROFIT_OPERATION_SHARE = 6_000;
    uint256 public constant DEFAULT_PROFIT_BURN_SHARE = 2_000;

    /// @notice How long the slippage tax stays on after {launchTime}, then auto-stops.
    /// @dev    18 months at 30 days/month. Exact calendar definition to confirm with product.
    uint256 public constant SLIPPAGE_FEE_DURATION = 540 days;

    /// @notice Tax recipients (shares paid in MM). Fees are skipped until both are set.
    address public nftFeeRecipient;
    address public operationFeeRecipient;

    /// @notice Registered DEX pairs. A transfer from a pair = buy, to a pair = sell. MULTIPLE
    ///         pools are supported (the spec requires more than one pool). The Owner registers
    ///         each pool address via {setPair}/{batchSetPair}; taxes are paid in MM (never swapped),
    ///         so no router/quote-token wiring is needed here.
    mapping(address => bool) public isPair;

    /// @notice Fee-exempt accounts: trade with no slippage / profit tax.
    mapping(address => bool) public isFeeExempt;

    /// @notice Current buy/sell slippage tax rates (of {FEE_DENOMINATOR}); each capped at 10%.
    uint256 public buySlippageFeeBps;
    uint256 public sellSlippageFeeBps;
    /// @notice Configurable slippage-tax distribution split (of {BPS}); the three must sum to {BPS}.
    ///         Defaults to 2870 / 2870 / 4260.
    uint256 public slippageNftShare;
    uint256 public slippageOperationShare;
    uint256 public slippageBurnShare;

    /// @notice Launch time = when initial liquidity is added / trading opens. AUTO-STAMPED on the
    ///         first inflow of MM into a registered pair (see {_update}); or pre-scheduled via
    ///         {setLaunchTime}. Buying before it is blocked; the post-launch restriction window and
    ///         the {SLIPPAGE_FEE_DURATION} auto-stop are both measured from here. 0 = not launched.
    uint256 public launchTime;
    /// @notice Total length of the post-launch buy-restriction window (seconds) = sum of all tier
    ///         durations, set by {setTiers}. During [launchTime, launchTime + restrictionPeriod)
    ///         only whitelisted tiers may buy (anti-snipe); after it, anyone can buy. Selling is
    ///         never restricted. 0 = no restriction (open to all the moment it launches).
    uint256 public restrictionPeriod;
    /// @notice Number of configured restriction phases (tiers 1..tierCount = A, B, C, ...).
    uint8 public tierCount;

    /// @notice Per-address whitelist tier id (0 = not whitelisted). Lower tier id = higher priority
    ///         = smaller {TierConfig.startOffset}, so it opens earlier in the restriction window.
    mapping(address => uint8) public whitelistTier;

    struct TierConfig {
        uint256 startOffset; // seconds after launch this tier opens (cumulative sum of prior phases)
        uint256 buyCap; // per-address cumulative buy cap (in MM) during the restriction window
    }
    /// @notice Config per tier id. Phases are CONTIGUOUS and ordered: tier 1 = Contributor (offset 0),
    ///         tier 2 = Pioneer (offset = phase-1 duration), tier 3 = C (offset = phase-1+2), ...
    mapping(uint8 => TierConfig) public tierConfigs;
    /// @notice Cumulative MM a buyer has bought during the restriction window (against the cap).
    mapping(address => uint256) public restrictedBought;

    /// @notice Profit tax (sell-only) rate of {BPS} and on/off switch (off by default).
    uint256 public profitTaxBps;
    bool public profitTaxEnabled;
    /// @notice Configurable profit-tax distribution split (of {BPS}); the three must sum to {BPS}.
    ///         Defaults to 2000 / 6000 / 2000.
    uint256 public profitNftShare;
    uint256 public profitOperationShare;
    uint256 public profitBurnShare;
    /// @notice Live-price source (MMPriceFeed) for the profit tax. Cost basis is tracked only while
    ///         this is set; the profit tax cannot be enabled without it.
    IMMPriceFeed public priceFeed;
    /// @notice Per-address weighted-average buy cost (quote per MM, 1e18). Set on buys at the live
    ///         pool price; carried over (weighted) on wallet-to-wallet transfers. The profit tax on
    ///         a sell only hits the gain above this. 0 = no recorded cost (treated as all-profit).
    mapping(address => uint256) public avgCostPrice;

    error ZeroAddress();
    error InvalidArrayLength();
    error InvalidParam();
    error InvalidTier();
    error AlreadyLaunched();
    error NotLaunched();
    error NotWhitelisted();
    error TierNotOpenYet();
    error BuyCapExceeded();
    error PriceFeedNotSet();

    event FeeRecipientsUpdated(address indexed nftRecipient, address indexed operationRecipient);
    event FeeExemptUpdated(address indexed account, bool exempt);
    event PairUpdated(address indexed pair, bool isPair);
    event SlippageFeesUpdated(uint256 buySlippageFeeBps, uint256 sellSlippageFeeBps);
    event SlippageTaxSharesUpdated(uint256 nftShare, uint256 operationShare, uint256 burnShare);
    event LaunchTimeUpdated(uint256 launchTime);
    event ProfitTaxUpdated(bool enabled, uint256 profitTaxBps);
    event ProfitTaxSharesUpdated(uint256 nftShare, uint256 operationShare, uint256 burnShare);
    event PriceFeedUpdated(address indexed priceFeed);
    event TierConfigured(uint8 indexed tier, uint256 startOffset, uint256 buyCap);
    event TiersConfigured(uint8 tierCount, uint256 restrictionPeriod);
    event WhitelistTierAssigned(address indexed account, uint8 indexed tier);
    event SlippageFeeCollected(address indexed from, uint256 nftFee, uint256 operationFee, uint256 burnFee);
    event ProfitTaxCollected(address indexed from, uint256 nftFee, uint256 operationFee, uint256 burnFee);

    /**
     * @notice Deploy the token: the deployer ({msg.sender}) becomes the owner AND the initial
     *         supply receiver (the full supply is minted to it); set tax recipients and seed the
     *         default 6.969% split. DEX pairs are registered separately via {setPair}.
     * @param nftFeeRecipient_ / operationFeeRecipient_ may be 0 (set later via {setFeeRecipients});
     *        the slippage tax is skipped until both are set.
     */
    constructor(string memory name_, string memory symbol_, address nftFeeRecipient_, address operationFeeRecipient_)
        ERC20(name_, symbol_)
        ERC20Permit(name_)
        Ownable(msg.sender)
    {
        address deployer = msg.sender;

        buySlippageFeeBps = DEFAULT_SLIPPAGE_FEE;
        sellSlippageFeeBps = DEFAULT_SLIPPAGE_FEE;
        slippageNftShare = DEFAULT_SLIPPAGE_NFT_SHARE;
        slippageOperationShare = DEFAULT_SLIPPAGE_OPERATION_SHARE;
        slippageBurnShare = DEFAULT_SLIPPAGE_BURN_SHARE;

        profitNftShare = DEFAULT_PROFIT_NFT_SHARE;
        profitOperationShare = DEFAULT_PROFIT_OPERATION_SHARE;
        profitBurnShare = DEFAULT_PROFIT_BURN_SHARE;

        if (nftFeeRecipient_ != address(0)) nftFeeRecipient = nftFeeRecipient_;
        if (operationFeeRecipient_ != address(0)) operationFeeRecipient = operationFeeRecipient_;
        if (nftFeeRecipient != address(0) && operationFeeRecipient != address(0)) {
            emit FeeRecipientsUpdated(nftFeeRecipient, operationFeeRecipient);
        }

        // The deployer is both owner and supply receiver; it (and the contract) never pay tax.
        isFeeExempt[deployer] = true;
        isFeeExempt[address(this)] = true;

        _mint(deployer, TOTAL_SUPPLY);

        emit SlippageFeesUpdated(buySlippageFeeBps, sellSlippageFeeBps);
        emit SlippageTaxSharesUpdated(slippageNftShare, slippageOperationShare, slippageBurnShare);
    }

    // ============ Owner config ============

    function setFeeRecipients(address nftRecipient, address operationRecipient) external onlyOwner {
        if (nftRecipient == address(0) || operationRecipient == address(0)) revert ZeroAddress();
        nftFeeRecipient = nftRecipient;
        operationFeeRecipient = operationRecipient;
        emit FeeRecipientsUpdated(nftRecipient, operationRecipient);
    }

    function setFeeExempt(address account, bool exempt) external onlyOwner {
        if (account == address(0)) revert ZeroAddress();
        isFeeExempt[account] = exempt;
        emit FeeExemptUpdated(account, exempt);
    }

    function batchSetFeeExempt(address[] calldata accounts, bool exempt) external onlyOwner {
        uint256 len = accounts.length;
        for (uint256 i = 0; i < len; ++i) {
            if (accounts[i] == address(0)) revert ZeroAddress();
            isFeeExempt[accounts[i]] = exempt;
            emit FeeExemptUpdated(accounts[i], exempt);
        }
    }

    /// @notice Register/unregister a DEX pair for buy/sell detection (supports multiple pools).
    function setPair(address pair, bool registered) external onlyOwner {
        if (pair == address(0)) revert ZeroAddress();
        isPair[pair] = registered;
        emit PairUpdated(pair, registered);
    }

    function batchSetPair(address[] calldata pairs, bool registered) external onlyOwner {
        uint256 len = pairs.length;
        for (uint256 i = 0; i < len; ++i) {
            if (pairs[i] == address(0)) revert ZeroAddress();
            isPair[pairs[i]] = registered;
            emit PairUpdated(pairs[i], registered);
        }
    }

    /// @notice Update buy/sell slippage tax rates. Each rate is of {FEE_DENOMINATOR} and must not
    ///         exceed {MAX_SLIPPAGE_FEE}. Set both to 0 to disable the slippage tax.
    function setSlippageFees(uint256 buySlippageFeeBps_, uint256 sellSlippageFeeBps_) external onlyOwner {
        if (buySlippageFeeBps_ > MAX_SLIPPAGE_FEE || sellSlippageFeeBps_ > MAX_SLIPPAGE_FEE) {
            revert InvalidParam();
        }
        buySlippageFeeBps = buySlippageFeeBps_;
        sellSlippageFeeBps = sellSlippageFeeBps_;
        emit SlippageFeesUpdated(buySlippageFeeBps_, sellSlippageFeeBps_);
    }

    /// @notice Set how the collected slippage tax is split across NFT / operation / burn. The three
    ///         shares (of {BPS}) must sum to {BPS}.
    function setSlippageTaxShares(uint256 nftShare, uint256 operationShare, uint256 burnShare) external onlyOwner {
        if (nftShare + operationShare + burnShare != BPS) revert InvalidParam();
        slippageNftShare = nftShare;
        slippageOperationShare = operationShare;
        slippageBurnShare = burnShare;
        emit SlippageTaxSharesUpdated(nftShare, operationShare, burnShare);
    }

    /// @notice Optionally PRE-SCHEDULE the launch time (e.g. a future open). Normally unnecessary —
    ///         {launchTime} is auto-stamped when initial liquidity is added (see {_update}). Only
    ///         settable while not yet launched; once set/detected it is immutable (the 18-month
    ///         auto-stop and restriction window key off it, so it can't be moved after the fact).
    function setLaunchTime(uint256 launchTime_) external onlyOwner {
        if (launchTime != 0) revert AlreadyLaunched();
        if (launchTime_ == 0) revert InvalidParam();
        launchTime = launchTime_;
        emit LaunchTimeUpdated(launchTime_);
    }

    /// @notice Set the live-price source (MMPriceFeed) used by the profit tax / cost tracking.
    ///         May be 0 to disable cost tracking (only allowed while the profit tax is off).
    function setPriceFeed(address priceFeed_) external onlyOwner {
        if (priceFeed_ == address(0) && profitTaxEnabled) revert PriceFeedNotSet();
        priceFeed = IMMPriceFeed(priceFeed_);
        emit PriceFeedUpdated(priceFeed_);
    }

    /// @notice Enable/disable the sell-side profit tax and set its rate (of {BPS}). Enabling requires
    ///         a configured {priceFeed} (the tax reads the live pool price to size the realised gain).
    function setProfitTax(bool enabled, uint256 profitTaxBps_) external onlyOwner {
        if (profitTaxBps_ > BPS) revert InvalidParam();
        if (enabled && address(priceFeed) == address(0)) revert PriceFeedNotSet();
        profitTaxEnabled = enabled;
        profitTaxBps = profitTaxBps_;
        emit ProfitTaxUpdated(enabled, profitTaxBps_);
    }

    /// @notice Set how the collected profit tax is split across NFT / operation / burn. The three
    ///         shares (of {BPS}) must sum to {BPS}.
    function setProfitTaxShares(uint256 nftShare, uint256 operationShare, uint256 burnShare) external onlyOwner {
        if (nftShare + operationShare + burnShare != BPS) revert InvalidParam();
        profitNftShare = nftShare;
        profitOperationShare = operationShare;
        profitBurnShare = burnShare;
        emit ProfitTaxSharesUpdated(nftShare, operationShare, burnShare);
    }

    /// @notice Configure the post-launch restriction phases IN ORDER: tier 1 = A (Contributor),
    ///         2 = B (Pioneer), 3 = C, ... `durations[i]` / `buyCaps[i]` configure tier (i+1).
    ///         Phases are CONTIGUOUS — tier k opens at the sum of the previous durations, and the
    ///         whole restriction window = sum(durations); after it, anyone may buy. This REPLACES
    ///         all prior tiers (pass the full ordered list). All durations and caps must be > 0.
    function setTiers(uint256[] calldata durations, uint256[] calldata buyCaps) external onlyOwner {
        // Fully replaces the current config; callable any time, INCLUDING after launch — operators
        // may tune the restriction phases/caps during operation. (Changing restrictionPeriod after
        // launch shifts when the window ends, since it is measured from the fixed launchTime.)
        uint256 n = durations.length;
        if (n == 0 || n != buyCaps.length) revert InvalidArrayLength();
        if (n > type(uint8).max) revert InvalidParam();

        uint256 offset = 0;
        for (uint256 i = 0; i < n; ++i) {
            if (durations[i] == 0 || buyCaps[i] == 0) revert InvalidParam();
            uint8 tier = uint8(i + 1);
            tierConfigs[tier] = TierConfig({startOffset: offset, buyCap: buyCaps[i]});
            emit TierConfigured(tier, offset, buyCaps[i]);
            offset += durations[i]; // next tier opens right after this phase (contiguous)
        }
        // Clear any stale tiers left by a previous, larger configuration.
        for (uint256 t = n + 1; t <= tierCount; ++t) {
            delete tierConfigs[uint8(t)];
        }
        tierCount = uint8(n);
        restrictionPeriod = offset; // total window = sum of all phase durations
        emit TiersConfigured(uint8(n), offset);
    }

    /// @notice Assign accounts to a whitelist tier (0 to remove). Non-zero tiers must be configured
    ///         (1..{tierCount}) via {setTiers} first.
    function batchSetWhitelistTier(address[] calldata accounts, uint8 tier) external onlyOwner {
        if (tier > tierCount) revert InvalidTier();
        uint256 len = accounts.length;
        for (uint256 i = 0; i < len; ++i) {
            if (accounts[i] == address(0)) revert ZeroAddress();
            whitelistTier[accounts[i]] = tier;
            emit WhitelistTierAssigned(accounts[i], tier);
        }
    }

    // ============ Views ============

    /// @notice Whether the slippage tax is currently charged (until the 18-month auto-stop after launch).
    function slippageFeeActive() public view returns (bool) {
        return block.timestamp < launchTime + SLIPPAGE_FEE_DURATION;
    }

    /// @notice Whether trading has launched (launch time set and reached).
    function launched() public view returns (bool) {
        return launchTime != 0 && block.timestamp >= launchTime;
    }

    /// @notice Whether the post-launch buy restriction is in effect (only whitelisted tiers may buy).
    ///         False before launch and after the restriction window has elapsed.
    function buyRestrictionActive() public view returns (bool) {
        return launched() && block.timestamp < launchTime + restrictionPeriod;
    }

    // ============ Transfer hook ============

    function _update(address from, address to, uint256 value) internal override {
        bool isBuy = isPair[from];
        bool isSell = isPair[to];

        // Auto-detect launch: the first inflow of MM into a registered pair IS the initial liquidity
        // add — before launch only exempt holders own MM, so nobody else can move it into a pair.
        // Stamp launchTime once, here, BEFORE the exempt short-circuit (the LP provider is exempt).
        // A manual {setLaunchTime} (future pre-schedule) takes precedence: it leaves launchTime != 0,
        // so this never overwrites it.
        if (launchTime == 0 && isSell && from != address(0)) {
            launchTime = block.timestamp;
            emit LaunchTimeUpdated(block.timestamp);
        }

        // Mints/burns and any transfer touching an exempt party pass through untaxed.
        if (from == address(0) || to == address(0) || isFeeExempt[from] || isFeeExempt[to]) {
            super._update(from, to, value);
            return;
        }

        // Buy restriction: buying is blocked before launch; during the post-launch window only
        // whitelisted tiers may buy (cumulatively, within their cap). Sells/transfers are not gated.
        if (isBuy) _enforceBuyLimit(to, value);

        bool trackCost = address(priceFeed) != address(0);

        // Only buys and sells are taxed; wallet-to-wallet transfers are not — but the receiver
        // INHERITS the sender's average cost (weighted in), so cost basis follows the tokens.
        if (!isBuy && !isSell) {
            if (trackCost) _accrueCost(to, value, avgCostPrice[from]);
            super._update(from, to, value);
            return;
        }

        uint256 remaining = value;
        bool recipientsReady = nftFeeRecipient != address(0) && operationFeeRecipient != address(0);

        if (recipientsReady && slippageFeeActive()) {
            uint256 slippageFeeBps = isBuy ? buySlippageFeeBps : sellSlippageFeeBps;
            remaining = _collectSlippageFee(from, remaining, slippageFeeBps);
        }
        if (isSell && profitTaxEnabled && recipientsReady) {
            remaining = _collectProfitTax(from, remaining, value);
        }
        // Record the buyer's cost at the live pool price on the net amount actually received.
        if (isBuy && trackCost) {
            _accrueCost(to, remaining, priceFeed.getPoolPrice());
        }

        super._update(from, to, remaining);
    }

    // ============ Internal ============

    function _enforceBuyLimit(address buyer, uint256 value) internal {
        uint256 launch = launchTime;
        // Buying before launch (or before a future launch time) is blocked.
        if (launch == 0 || block.timestamp < launch) revert NotLaunched();

        uint256 elapsed = block.timestamp - launch;
        if (elapsed >= restrictionPeriod) return; // restriction window passed: open to everyone

        // Within the restriction window: buyer must belong to a tier that has already opened.
        // Higher-priority tiers (smaller startOffset) stay open through later phases (cumulative).
        // `tier > tierCount` guards an address assigned to a tier later removed by a re-config.
        uint8 tier = whitelistTier[buyer];
        if (tier == 0 || tier > tierCount) revert NotWhitelisted();

        TierConfig memory cfg = tierConfigs[tier];
        if (elapsed < cfg.startOffset) revert TierNotOpenYet();

        uint256 bought = restrictedBought[buyer] + value;
        if (bought > cfg.buyCap) revert BuyCapExceeded();
        restrictedBought[buyer] = bought;
    }

    /// @dev Take the slippage tax in MM and distribute the shares directly (no swap).
    function _collectSlippageFee(address from, uint256 amount, uint256 slippageFeeBps)
        internal
        returns (uint256 remaining)
    {
        uint256 tax = (amount * slippageFeeBps) / FEE_DENOMINATOR;
        if (tax == 0) return amount;

        uint256 nftFee = (tax * slippageNftShare) / BPS;
        uint256 operationFee = (tax * slippageOperationShare) / BPS;
        uint256 burnFee = tax - nftFee - operationFee;

        if (nftFee > 0) super._update(from, nftFeeRecipient, nftFee);
        if (operationFee > 0) super._update(from, operationFeeRecipient, operationFee);
        if (burnFee > 0) super._update(from, DEAD_ADDRESS, burnFee);

        emit SlippageFeeCollected(from, nftFee, operationFee, burnFee);
        remaining = amount - tax;
    }

    /// @dev Sell-side profit tax: tax only the realised GAIN over the seller's average cost, split
    ///      20/60/20 (paid in MM). With live price `p` and cost `c` (quote per MM), the gain fraction
    ///      of the sale is (p - c)/p, so taxable MM = grossSell * (p - c)/p, taxed at `profitTaxBps`.
    ///      No gain (p <= c) -> no tax. Cost basis is unchanged by a sell (weighted-average method).
    function _collectProfitTax(address from, uint256 remaining, uint256 grossSell)
        internal
        returns (uint256 newRemaining)
    {
        uint256 p = priceFeed.getPoolPrice();
        uint256 c = avgCostPrice[from];
        if (p <= c) return remaining; // sold at/below cost -> no profit -> no tax

        uint256 profitMM = FullMath.mulDiv(grossSell, p - c, p); // MM portion that is gain
        uint256 tax = (profitMM * profitTaxBps) / BPS;
        if (tax > remaining) tax = remaining;
        if (tax == 0) return remaining;

        uint256 nftFee = (tax * profitNftShare) / BPS;
        uint256 operationFee = (tax * profitOperationShare) / BPS;
        uint256 burnFee = tax - nftFee - operationFee;

        if (nftFee > 0) super._update(from, nftFeeRecipient, nftFee);
        if (operationFee > 0) super._update(from, operationFeeRecipient, operationFee);
        if (burnFee > 0) super._update(from, DEAD_ADDRESS, burnFee);

        emit ProfitTaxCollected(from, nftFee, operationFee, burnFee);
        newRemaining = remaining - tax;
    }

    /// @dev Fold `received` MM acquired at `unitCost` (quote per MM, 1e18) into `account`'s
    ///      weighted-average cost. Uses the pre-credit balance, so call BEFORE super._update.
    function _accrueCost(address account, uint256 received, uint256 unitCost) internal {
        if (received == 0) return;
        uint256 prevBal = balanceOf(account);
        uint256 newBal = prevBal + received;
        // weighted average of existing holdings (at their cost) and the new inflow (at unitCost)
        avgCostPrice[account] = (prevBal * avgCostPrice[account] + received * unitCost) / newBal;
    }
}
