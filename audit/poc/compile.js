const solc = require('solc');
const fs = require('fs');
const path = require('path');

const HERE = __dirname;
const ROOT = path.resolve(HERE, '../../contracts/MMToken');
const OZ = path.join(ROOT, 'lib/openzeppelin-contracts/contracts');

// Extra mock sources injected for the PoC harness
const MOCKS = fs.readFileSync(path.join(HERE, 'Mocks.sol'), 'utf8');

function resolve(p) {
  if (p.startsWith('@openzeppelin/contracts/')) {
    return path.join(OZ, p.slice('@openzeppelin/contracts/'.length));
  }
  return p;
}

const input = {
  language: 'Solidity',
  sources: {
    'src/mm/MMToken.sol': { content: fs.readFileSync(path.join(ROOT, 'src/mm/MMToken.sol'), 'utf8') },
    'Mocks.sol': { content: MOCKS },
  },
  settings: {
    optimizer: { enabled: true, runs: 10 },
    evmVersion: 'cancun',
    outputSelection: { '*': { '*': ['abi', 'evm.bytecode.object', 'evm.deployedBytecode.object'] } },
  },
};

function findImports(importPath) {
  try {
    const real = resolve(importPath);
    return { contents: fs.readFileSync(real, 'utf8') };
  } catch (e) {
    // relative import resolution from src/mm/ and src/libraries/
    for (const base of [path.join(ROOT, 'src/mm'), path.join(ROOT, 'src/libraries'), ROOT, OZ]) {
      try { return { contents: fs.readFileSync(path.resolve(base, importPath), 'utf8') }; } catch (_) {}
    }
    return { error: 'not found: ' + importPath };
  }
}

const out = JSON.parse(solc.compile(JSON.stringify(input), { import: findImports }));
const errs = (out.errors || []).filter(e => e.severity === 'error');
if (errs.length) { console.error(errs.map(e => e.formattedMessage).join('\n')); process.exit(1); }

const artifacts = {};
for (const f of Object.keys(out.contracts)) {
  for (const c of Object.keys(out.contracts[f])) {
    artifacts[c] = {
      abi: out.contracts[f][c].abi,
      bytecode: out.contracts[f][c].evm.bytecode.object,
    };
  }
}
fs.writeFileSync(path.join(HERE, 'artifacts.json'), JSON.stringify(artifacts));
console.log('compiled:', Object.keys(artifacts).join(', '));
