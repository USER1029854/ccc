"""Read live MMToken state from BSC (keyless public RPC) to pin current risk."""
import json, urllib.request
from eth_utils import keccak, to_checksum_address
from eth_abi import decode

RPCS = ["https://bsc-dataseed.binance.org", "https://binance.llamarpc.com",
        "https://bsc-dataseed1.defibit.io", "https://bsc.publicnode.com"]
MM   = "0xd9D3dAd2EfeD7eE99F1363FAC549f5E476F19A5a"
PAIR = "0x6f6A6eAbBf07af11EA58Ba523cF74618F45FD190"
USDT = "0x55d398326f99059fF775485246999027B3197955"

def sel(sig): return keccak(text=sig)[:4]
def enc_addr(a): return bytes(12) + bytes.fromhex(a[2:])

def rpc(method, params):
    body = json.dumps({"jsonrpc":"2.0","id":1,"method":method,"params":params}).encode()
    last = None
    for u in RPCS:
        try:
            req = urllib.request.Request(u, data=body, headers={"Content-Type":"application/json"})
            r = json.load(urllib.request.urlopen(req, timeout=25))
            if "result" in r: return r["result"]
            last = r
        except Exception as e:
            last = e
    raise RuntimeError(f"all RPCs failed: {last}")

def call(to, sig, argtypes=None, args=None):
    data = sel(sig)
    if args:
        for t,a in zip(argtypes,args):
            if t=="address": data += enc_addr(a)
    out = rpc("eth_call", [{"to":to, "data":"0x"+data.hex()}, "latest"])
    return bytes.fromhex(out[2:]) if out and out!="0x" else b""

def u(b): return int.from_bytes(b, "big") if b else 0
def s(b): 
    # decode a solidity string return
    try: return decode(["string"], b)[0]
    except Exception: return None

blk = int(rpc("eth_blockNumber", []), 16)
ts  = int(rpc("eth_getBlockByNumber", ["latest", False])["timestamp"], 16)
print(f"BSC head: block {blk:,}  timestamp {ts}")

# identity check
print("\n-- identity --")
print("  name  :", s(call(MM,"name()")))
print("  symbol:", s(call(MM,"symbol()")))
print("  totalSupply:", u(call(MM,"totalSupply()"))//10**18, "MM")

print("\n-- launch / anti-snipe state --")
lt   = u(call(MM,"launchTime()"))
isp  = u(call(MM,"isPair(address)",["address"],[PAIR]))
rp   = u(call(MM,"restrictionPeriod()"))
tc   = u(call(MM,"tierCount()"))
lau  = u(call(MM,"launched()"))
bra  = u(call(MM,"buyRestrictionActive()"))
sfa  = u(call(MM,"slippageFeeActive()"))
print(f"  launchTime()          = {lt}")
print(f"  isPair(PAIR)          = {bool(isp)}")
print(f"  restrictionPeriod()   = {rp} s")
print(f"  tierCount()           = {tc}")
print(f"  launched()            = {bool(lau)}")
print(f"  buyRestrictionActive()= {bool(bra)}")
print(f"  slippageFeeActive()   = {bool(sfa)}")

print("\n-- pool --")
mm_in_pair = u(call(MM,"balanceOf(address)",["address"],[PAIR]))
print(f"  MM balance held by pair = {mm_in_pair//10**18:,} MM")
try:
    t0 = "0x"+call(PAIR,"token0()")[-20:].hex(); t1 = "0x"+call(PAIR,"token1()")[-20:].hex()
    print(f"  pair token0 = {to_checksum_address(t0)}")
    print(f"  pair token1 = {to_checksum_address(t1)}")
except Exception as e:
    print("  pair token0/1 read failed:", e)

# interpret
print("\n== VERDICT ==")
if lt == 0 and isp:
    print("  PRE-LAUNCH + PAIR REGISTERED -> LIVE-EXPLOITABLE NOW: any wallet can seize launchTime this block.")
elif lt == 0 and not isp:
    print("  launchTime==0 but this pair NOT registered -> not exploitable via THIS pair yet.")
elif lt != 0:
    import datetime
    end_win = lt + rp
    print(f"  ALREADY LAUNCHED at {lt} ({datetime.datetime.utcfromtimestamp(lt)} UTC).")
    print(f"  F-1 no longer exploitable (launchTime is write-once).")
    print(f"  restriction window ends at {end_win} ; now={ts} ; window active = {ts < end_win}")
    print(f"  seconds since launch = {ts-lt:,}  (restrictionPeriod={rp})")
