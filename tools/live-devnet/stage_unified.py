"""Stage isolated v3 packages or check a disposable local v3 node. Never signs."""
import argparse
import base64
from graphlib import TopologicalSorter
import json
from pathlib import Path
import re

from common import ROOT, package_path, source_digest
from rpc import RPC, json_view, response_data, text_view

OWNER = 'g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl'
PREFIX = f'/{OWNER}/gaze/'
REALMS = f'gno.land/r{PREFIX}v3/'
PACKAGES = {
    'p': 'amm errors feehook ledger math mpt router'.split(),
    'r': 'amm gaspm markets orderbook pamm pm pmrouter resolver router shares stateoracle'.split(),
}
ACTIONS = {
    'router': {'BuyUnified', 'SellUnified', 'QuoteBuyUnifiedJSON', 'QuoteSellUnifiedJSON'},
    'pmrouter': {'MakeOrder', 'ReplaceOrder', 'CancelOrder', 'ClaimProceeds', 'RegisterFromRouter',
                 'FrontendDepthJSON', 'FrontendOrdersJSON'},
}


def stage(out, *, payoutresolver_only=False):
    # The path is also a capability: rewrite custody checks and gnoweb links,
    # not just module declarations and imports. Never overlay a prior stage.
    selected = {'r': ['payoutresolver']} if payoutresolver_only else PACKAGES
    packages = {}
    for kind, names in selected.items():
        for name in names:
            source = ROOT / kind / 'gaze' / name
            module = f'gno.land/{kind}{PREFIX}{name}'
            if package_path(source) != module:
                raise ValueError(f'expected {module} in {source}')
            packages[module] = source

    allowed = set(packages) | {'gno.land/p/nt/avl/v0', 'gno.land/p/onbloc/uint256/v0'}
    if payoutresolver_only:
        # Published v3 modules are dependencies, not part of this stage.
        allowed.update(f'gno.land/{kind}{PREFIX}{name}'
                       for kind, names in PACKAGES.items() for name in names)
    graph = TopologicalSorter()
    files = {}
    for module, source in packages.items():
        deps = set()
        sources = sorted(p for p in source.glob('*.gno') if not p.name.endswith(('_test.gno', '_filetest.gno')))
        if not sources:
            raise ValueError(f'empty package: {source}')
        for path in [source / 'gnomod.toml', *sources]:
            text = path.read_text()
            if re.search(re.escape(PREFIX) + r'v[0-9]+/', text):
                raise ValueError(f'already versioned path in {path}')
            for ref in re.findall(r'"(gno[.]land/[pr]/[^"\n]+)"', text):
                if ref not in allowed:
                    raise ValueError(f'unreviewed package {ref} in {path}')
            if path.suffix == '.gno':
                deps.update(re.findall(r'^\s*(?:import\s+)?(?:\w+\s+)?"(gno[.]land/[pr]/[^"\n]+)"', text, re.M))
            files[path.relative_to(ROOT)] = text.replace(PREFIX, PREFIX + 'v3/')
        notice = source / 'NOTICE.md'
        if notice.exists():
            files[notice.relative_to(ROOT)] = notice.read_text()
        graph.add(module, *sorted(deps.intersection(packages)))
    order = [p.replace(PREFIX, PREFIX + 'v3/') for p in graph.static_order()]
    out.mkdir(parents=True)
    for relative, text in files.items():
        target = out / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)
    (out / 'gnowork.toml').write_text((ROOT / 'gnowork.toml').read_text())
    return order


def check(rpc, staged, market):
    if market is not None and not re.fullmatch('[0-9a-f]{64}', market):
        raise ValueError('expected one lowercase market ID')
    status = rpc.call('status', {}, 'status')
    if status['node_info']['network'] != 'gaze-local' or status['sync_info']['catching_up'] is not False:
        raise ValueError('expected a synced gaze-local node')

    def query(path, data, name):
        result = rpc.call('abci_query', {'path': 'vm/' + path, 'data': base64.b64encode(data.encode()).decode(),
                                         'height': '0', 'prove': False}, name)
        return response_data(result)

    version = json_view(rpc.query(REALMS + 'router.FrontendVersionJSON()', 'version'))
    if (version['abi'] != 'gauge-live-v1' or version['schemaVersion'] != 1 or version['chainId'] != 'gaze-local'
            or version.get('pmrouterPath') != REALMS + 'pmrouter'
            or version['coinDenom'] != 'ugnot' or version['shareDecimals'] != 6 or version.get('unifiedExecution') is not True):
        raise ValueError('unexpected or legacy router ABI')
    for realm, required in ACTIONS.items():
        signatures = json.loads(query('qfuncs', REALMS + realm, 'abi-' + realm))
        missing = required.difference(f['FuncName'] for f in signatures)
        if missing:
            raise ValueError(f'{realm} missing {sorted(missing)}')

    # Compare both the file set and the bytes. Checking just known files
    # would miss an extra init function or another exported transfer method.
    for kind, names in PACKAGES.items():
        for name in names:
            folder = staged / kind / 'gaze' / name
            module = package_path(folder)
            label = kind + '-' + name
            listing = query('qfile', module, label).decode().splitlines()
            if sorted(f for f in listing if f.endswith('.gno')) != sorted(p.name for p in folder.glob('*.gno')):
                raise ValueError('unexpected source list: ' + module)

    def compare(path, relative, expected):
        if query('qfile', path, relative.replace('/', '-')) != expected:
            raise ValueError('different source: ' + path)

    digest = source_digest(staged, compare)
    if market is not None:
        arg = f'("{market}")'
        record = json_view(rpc.query(REALMS + 'router.FrontendMarketJSON' + arg, 'market'))
        depth = json_view(rpc.query(REALMS + 'pmrouter.FrontendDepthJSON' + arg, 'depth'))
        fee = text_view(rpc.query(REALMS + 'pmrouter.FeeIdOf' + arg, 'fee'))
        if (record['id'] != market or record['open'] is not True or record['bootstrapped'] is not True
                or depth['marketId'] != market or depth['registered'] is not True or not fee or record['feeId'] != fee):
            raise ValueError('market closed, unregistered or fee mismatch')
    return digest


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('out', type=Path, help='new output directory')
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--payoutresolver-only', action='store_true',
                      help='stage only the proposed payoutresolver realm against existing v3 paths, offline')
    mode.add_argument('--check-port', type=int, help='also verify a local v3 node on 127.0.0.1')
    parser.add_argument('--market', help='also check one open market on the local node')
    args = parser.parse_args(argv)
    if args.market is not None and args.check_port is None:
        parser.error('--market requires --check-port')
    order = stage(args.out, payoutresolver_only=args.payoutresolver_only)
    print('Local source stage (dependency order):', *order, sep='\n')
    if args.payoutresolver_only:
        print('Offline only: existing v3 dependencies required; no node or deployment checked.')
    elif args.check_port is not None:
        rpc = RPC(f'http://127.0.0.1:{args.check_port}', args.out / 'evidence')
        print('Local node source digest:', check(rpc, args.out, args.market))
    else:
        print('Source digest (no node checked):', source_digest(args.out))


if __name__ == '__main__':
    main()
