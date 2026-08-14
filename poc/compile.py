"""Compile MMToken.sol exactly as deployed: solc 0.8.28, optimizer runs=10, EVM=cancun."""
import json, solcx
from pathlib import Path

ROOT = Path("/home/user/ccc/contracts/MMToken")

def compile_mmtoken():
    sources = {}
    # main + local lib
    for p in ROOT.rglob("*.sol"):
        rel = str(p.relative_to(ROOT))
        sources[rel] = {"content": p.read_text()}
    std = {
        "language": "Solidity",
        "sources": sources,
        "settings": {
            "optimizer": {"enabled": True, "runs": 10},
            "evmVersion": "cancun",
            "remappings": ["@openzeppelin/=lib/openzeppelin-contracts/"],
            "outputSelection": {"*": {"*": ["abi", "evm.bytecode.object"]}},
        },
    }
    out = solcx.compile_standard(std, solc_version="0.8.28", base_path=str(ROOT), allow_paths=[str(ROOT)])
    c = out["contracts"]["src/mm/MMToken.sol"]["MMToken"]
    return c["evm"]["bytecode"]["object"], c["abi"]

if __name__ == "__main__":
    bc, abi = compile_mmtoken()
    print("creation bytecode length (bytes):", len(bc)//2)
    print("abi entries:", len(abi))
    fns = [e["name"] for e in abi if e.get("type")=="function"]
    print("has launchTime/setPair/setTiers:", all(x in fns for x in ["launchTime","setPair","setTiers","setLaunchTime","transfer","balanceOf"]))
