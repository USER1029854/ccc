"""
Executable PoC harness for the MMToken audit (pyrevm + real compiled bytecode).
"""
import json
import os
from pyrevm import EVM, BlockEnv
from eth_utils import keccak, to_checksum_address
from eth_abi import encode as abi_encode, decode as abi_decode

HERE = os.path.dirname(os.path.abspath(__file__))
ART = json.load(open(os.path.join(HERE, 'artifacts.json')))

OWNER    = to_checksum_address('0x' + '11' * 20)
ATTACKER = to_checksum_address('0x' + 'a7' * 20)
NFT      = to_checksum_address('0x' + '22' * 20)
OPS      = to_checksum_address('0x' + '33' * 20)
VICTIM   = to_checksum_address('0x' + '44' * 20)
WL       = to_checksum_address('0x' + '55' * 20)  # whitelisted tier-1 buyer

T0 = 1_760_000_000  # "now" at deployment


def sel(sig):
    return keccak(text=sig)[:4]


class Chain:
    def __init__(self):
        self.evm = EVM()
        self.ts = T0
        for a in (OWNER, ATTACKER, NFT, OPS, VICTIM, WL):
            self.evm.set_balance(a, 10**20)
        self._sync_block()

    def _sync_block(self):
        self.evm.set_block_env(BlockEnv(number=1, timestamp=self.ts))

    def warp(self, seconds):
        self.ts += seconds
        self._sync_block()

    def deploy(self, name, arg_types=(), args=()):
        code = bytes.fromhex(ART[name]['bytecode'])
        if arg_types:
            code += abi_encode(list(arg_types), list(args))
        return to_checksum_address(self.evm.deploy(OWNER, code))

    def call(self, caller, to, sig, arg_types=(), args=(), ret_types=None):
        data = sel(sig)
        if arg_types:
            data += abi_encode(list(arg_types), list(args))
        out = self.evm.message_call(caller=caller, to=to, calldata=data)
        raw = bytes(out) if out else b''
        if ret_types:
            return abi_decode(list(ret_types), raw)
        return raw

    def try_call(self, caller, to, sig, arg_types=(), args=()):
        """Returns (ok, revert_info)."""
        try:
            self.call(caller, to, sig, arg_types, args)
            return True, None
        except Exception as e:
            return False, str(e)


ERRS = {
    'ZeroAddress()': None, 'InvalidArrayLength()': None, 'InvalidParam()': None,
    'InvalidTier()': None, 'AlreadyLaunched()': None, 'NotLaunched()': None,
    'NotWhitelisted()': None, 'TierNotOpenYet()': None, 'BuyCapExceeded()': None,
    'PriceFeedNotSet()': None,
}
SIG2ERR = {keccak(text=k)[:4].hex(): k for k in ERRS}


def decode_err(msg):
    for h, name in SIG2ERR.items():
        if h in (msg or '').lower().replace('0x', ''):
            return name
    return (msg or '')[:160]
