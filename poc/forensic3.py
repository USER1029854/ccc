import json, urllib.request
from eth_utils import keccak, to_checksum_address
RPCS=["https://bsc.publicnode.com","https://bsc-dataseed.binance.org","https://bsc-dataseed1.defibit.io","https://binance.llamarpc.com"]
MM="0xd9d3dad2efed7ee99f1363fac549f5e476f19a5a"; PAIR="0x6f6a6eabbf07af11ea58ba523cf74618f45fd190"
def rpc(m,p):
    body=json.dumps({"jsonrpc":"2.0","id":1,"method":m,"params":p}).encode(); last=None
    for u in RPCS:
        try:
            req=urllib.request.Request(u,data=body,headers={"Content-Type":"application/json"})
            r=json.load(urllib.request.urlopen(req,timeout=20))
            if r.get("result") is not None: return r["result"]
            last=r
        except Exception as e: last=e
    raise RuntimeError(str(last))
topic="0x"+keccak(text="LaunchTimeUpdated(uint256)").hex()
tsel="0x"+keccak(text='transfer(address,uint256)').hex()[:8]
setsel="0x"+keccak(text='setLaunchTime(uint256)').hex()[:8]
hits=[]
for bn in (112820490,112820491):
    blk=rpc("eth_getBlockByNumber",[hex(bn),True])
    for tx in blk["transactions"]:
        if tx.get("to") and tx["to"].lower()==MM:
            hits.append((bn,tx))
print(f"txs hitting MMToken in the 2 launch-ts blocks: {len(hits)}")
for bn,tx in hits:
    inp=tx["input"]; txh=tx["hash"]
    rc=rpc("eth_getTransactionReceipt",[txh])
    emitted=any(topic in (lg["topics"][0] if lg["topics"] else "") for lg in rc.get("logs",[]))
    print(f"\n  block {bn} tx {txh}")
    print(f"    from={to_checksum_address(tx['from'])} sel={inp[:10]} value={int(tx['value'],16)} gasUsed={int(rc['gasUsed'],16)} status={rc['status']}")
    print(f"    emitted LaunchTimeUpdated: {emitted}")
    if inp[:10].lower()==tsel:
        dest="0x"+inp[34:74]; amt=int(inp[74:138],16)
        print(f"    transfer(to={to_checksum_address(dest)}, amount={amt}) zero_value={amt==0} dest_is_PAIR={dest.lower()==PAIR.lower()}")
    elif inp[:10].lower()==setsel:
        print("    setLaunchTime() -> owner pre-scheduled")
    else:
        print("    other selector (router/LP add)")
if not hits:
    print("  none -> launchTime was set in an earlier block (pre-scheduled via setLaunchTime by owner).")
