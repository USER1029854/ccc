"""
Falsification tests for the secondary candidates (cost-basis manipulation,
exempt-sender basis gap, LP-exit lockout, rounding dust).
"""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from poc import *

DAY = 86400
E18 = 10**18
A = to_checksum_address('0x' + 'aa' * 20)
B = to_checksum_address('0x' + 'bb' * 20)


def fresh(price):
    c = Chain()
    for x in (A, B):
        c.evm.set_balance(x, 10**20)
    mm = c.deploy('MMToken', ('string', 'string', 'address', 'address'), ('MM', 'MM', NFT, OPS))
    pair = c.deploy('MockPair')
    feed = c.deploy('MockPriceFeed', ('uint256',), (price,))
    c.call(OWNER, mm, 'setPair(address,bool)', ('address', 'bool'), (pair, True))
    c.call(OWNER, mm, 'setPriceFeed(address)', ('address',), (feed,))
    # no tier config -> restrictionPeriod 0 -> open trading, keeps these tests focused
    c.call(OWNER, mm, 'transfer(address,uint256)', ('address', 'uint256'), (pair, 100_000_000 * E18))
    return c, mm, pair, feed


def cost(c, mm, who):
    return c.call(OWNER, mm, 'avgCostPrice(address)', ('address',), (who,), ('uint256',))[0]


def bal(c, mm, who):
    return c.call(OWNER, mm, 'balanceOf(address)', ('address',), (who,), ('uint256',))[0]


def buy(c, mm, pair, who, amt):
    c.call(who, pair, 'buy(address,address,uint256)', ('address', 'address', 'uint256'), (mm, who, amt))


print("=" * 78)
print("C1: can avgCostPrice be inflated for free by shuffling MM between wallets?")
print("=" * 78)
P_HI, P_LO = 2 * 10**15, 1 * 10**15
c, mm, pair, feed = fresh(P_HI)
buy(c, mm, pair, A, 1_000_000 * E18)                       # A buys high
c.call(OWNER, feed, 'setPrice(uint256)', ('uint256',), (P_LO,))
buy(c, mm, pair, B, 1_000_000 * E18)                       # B buys low
print(f"  start: A cost={cost(c,mm,A)/1e18:.6f} bal={bal(c,mm,A)/1e18:,.0f} | "
      f"B cost={cost(c,mm,B)/1e18:.6f} bal={bal(c,mm,B)/1e18:,.0f}")
mass0 = bal(c, mm, A) * cost(c, mm, A) + bal(c, mm, B) * cost(c, mm, B)
for i in range(6):                                          # shuffle back and forth
    c.call(A, mm, 'transfer(address,uint256)', ('address', 'uint256'), (B, bal(c, mm, A) - 1))
    c.call(B, mm, 'transfer(address,uint256)', ('address', 'uint256'), (A, bal(c, mm, B) - 1))
mass1 = bal(c, mm, A) * cost(c, mm, A) + bal(c, mm, B) * cost(c, mm, B)
print(f"  after 6 round-trips: A cost={cost(c,mm,A)/1e18:.6f} | B cost={cost(c,mm,B)/1e18:.6f}")
print(f"  cost-mass before={mass0/1e36:.6f}  after={mass1/1e36:.6f}  "
      f"drift={100*(mass1-mass0)/mass0:+.6f}%   max start cost={P_HI/1e18:.6f}")
print(f"  => neither wallet exceeds the highest price actually paid: "
      f"{max(cost(c,mm,A),cost(c,mm,B)) <= P_HI}")

print()
print("=" * 78)
print("C2: does a transfer from a FEE-EXEMPT sender skip cost accrual?")
print("=" * 78)
c, mm, pair, feed = fresh(P_HI)
buy(c, mm, pair, A, 1 * E18)                                # A buys 1 MM at the high price
print(f"  A buys 1 MM at p={P_HI/1e18:.6f} -> avgCost[A]={cost(c,mm,A)/1e18:.6f}, bal={bal(c,mm,A)/1e18:.4f}")
c.call(OWNER, mm, 'transfer(address,uint256)', ('address', 'uint256'), (A, 10_000_000 * E18))
print(f"  exempt owner sends A 10,000,000 MM -> avgCost[A]={cost(c,mm,A)/1e18:.6f} "
      f"(UNCHANGED), bal={bal(c,mm,A)/1e18:,.0f}")
c.call(OWNER, mm, 'setProfitTax(bool,uint256)', ('bool', 'uint256'), (True, 5000))
c.call(OWNER, feed, 'setPrice(uint256)', ('uint256',), (P_HI,))   # sell at the recorded cost
before = bal(c, mm, A)
c.call(A, mm, 'transfer(address,uint256)', ('address', 'uint256'), (pair, 1_000_000 * E18))
print(f"  A sells 1,000,000 MM at p == avgCost -> pair received "
      f"{bal(c,mm,pair)/1e18 - 100_000_000:,.2f} MM (6.969% slippage only, ZERO profit tax)")
print("  => real gap, but the untaxed gain is bounded by A's OWN holdings (proportional to stake)")

print()
print("=" * 78)
print("C3: does removing liquidity get treated as a 'buy' (taxed + restriction-gated)?")
print("=" * 78)
c = Chain()
mm = c.deploy('MMToken', ('string', 'string', 'address', 'address'), ('MM', 'MM', NFT, OPS))
pair = c.deploy('MockPair')
c.call(OWNER, mm, 'setTiers(uint256[],uint256[])', ('uint256[]', 'uint256[]'),
       ([7 * DAY], [1_000_000 * E18]))
c.call(OWNER, mm, 'setPair(address,bool)', ('address', 'bool'), (pair, True))
c.call(OWNER, mm, 'transfer(address,uint256)', ('address', 'uint256'), (pair, 10_000_000 * E18))
# VICTIM is a non-whitelisted LP trying to pull MM back out of the pair
ok, err = c.try_call(VICTIM, pair, 'buy(address,address,uint256)',
                     ('address', 'address', 'uint256'), (mm, VICTIM, 100 * E18))
print(f"  in-window LP exit (pair -> non-whitelisted LP): success={ok} revert={decode_err(err)}")
c.warp(8 * DAY)
c.call(VICTIM, pair, 'buy(address,address,uint256)', ('address', 'address', 'uint256'),
       (mm, VICTIM, 100 * E18))
print(f"  post-window LP exit of 100 MM -> LP actually received {bal(c,mm,VICTIM)/1e18:.4f} MM "
      f"(6.969% skimmed)")
print("  => real LP-side defect, but pure griefing/leak: the skim goes to protocol recipients,")
print("     no attacker gain, so it fails the disproportionality gate.")

print()
print("=" * 78)
print("C4: rounding - what trade size pays ZERO slippage tax?")
print("=" * 78)
c, mm, pair, feed = fresh(P_HI)
c.call(OWNER, mm, 'transfer(address,uint256)', ('address', 'uint256'), (A, 1_000_000 * E18))
for amt in (14, 15):
    before = bal(c, mm, pair)
    c.call(A, mm, 'transfer(address,uint256)', ('address', 'uint256'), (pair, amt))
    got = bal(c, mm, pair) - before
    print(f"  sell {amt} wei -> pair received {got} wei (tax = {amt - got} wei)")
print("  => tax-free only at <=14 wei; evading 6.969% on 1 MM needs ~7.1e16 txs. Not viable.")
