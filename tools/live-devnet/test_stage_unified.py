import base64
from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
import json
from pathlib import Path
import re
from tempfile import TemporaryDirectory
import unittest

from stage_unified import ACTIONS, REALMS, check, main, package_path, source_digest, stage

MARKET = 'ab' * 32


def response(data):
    return {'response': {'ResponseBase': {'Error': None, 'Data': base64.b64encode(data).decode()}}}


class LocalNode:
    def __init__(self, tree):
        self.modules = {package_path(f.parent): f.parent for f in tree.rglob('gnomod.toml')}
        self.chain = 'gaze-local'
        self.version = dict(schemaVersion=1, abi='gauge-live-v1', coinDenom='ugnot', shareDecimals=6,
                            chainId=self.chain, unifiedExecution=True, pmrouterPath=REALMS + 'pmrouter')
        self.actions = {name: funcs.copy() for name, funcs in ACTIONS.items()}
        self.registered = True
        self.fee = '30'
        self.extra = False
        self.changed = False

    def call(self, method, params, name):
        if method == 'status':
            return {'node_info': {'network': self.chain}, 'sync_info': {'catching_up': False}}
        path = base64.b64decode(params['data']).decode()
        if method != 'abci_query':
            raise AssertionError(method)
        if params['path'] == 'vm/qfuncs':
            funcs = self.actions[path.split('/')[-1]]
            return response(json.dumps([{'FuncName': f} for f in funcs]).encode())
        if params['path'] != 'vm/qfile':
            raise AssertionError(params['path'])
        if path in self.modules:
            names = [p.name for p in self.modules[path].iterdir()]
            if self.extra:
                names.append('extra.gno')
            return response('\n'.join(names).encode())
        module, name = path.rsplit('/', 1)
        return response(b'changed' if self.changed else (self.modules[module] / name).read_bytes())

    def query(self, expr, name):
        arg = f'("{MARKET}")'
        values = {'router.FrontendVersionJSON()': json.dumps(self.version),
                  'router.FrontendMarketJSON' + arg: json.dumps(dict(id=MARKET, open=True, bootstrapped=True, feeId='30')),
                  'pmrouter.FrontendDepthJSON' + arg: json.dumps(dict(marketId=MARKET, registered=self.registered)),
                  'pmrouter.FeeIdOf' + arg: self.fee}
        value = values[expr.removeprefix(REALMS)]
        return response(json.dumps({'results': [{'V': {'@type': '/gno.StringValue', 'value': value}}]}).encode())


class StagingTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temp = TemporaryDirectory()
        cls.addClassCleanup(temp.cleanup)
        cls.tree = Path(temp.name) / 'stage'
        cls.order = stage(cls.tree)

    def setUp(self):
        self.node = LocalNode(self.tree)

    def test_isolated_graph_and_preflight(self):
        self.assertCountEqual(self.node.modules, self.order)
        self.assertLess(self.order.index(REALMS + 'pmrouter'), self.order.index(REALMS + 'router'))
        self.assertLess(self.order.index(REALMS + 'router'), self.order.index(REALMS + 'markets'))
        self.assertFalse(list(self.tree.rglob('*test.gno')))
        self.assertFalse((self.tree / 'p/gaze/mpt/proofs').exists())
        self.assertEqual(check(self.node, self.tree, MARKET), source_digest(self.tree))
        with self.assertRaises(FileExistsError):
            stage(self.tree)

    def test_offline_payoutresolver_only(self):
        self.assertEqual(len(self.order), 18)
        self.assertNotIn(REALMS + 'payoutresolver', self.order)
        with TemporaryDirectory() as temp:
            out = Path(temp) / 'stage'
            with redirect_stdout(StringIO()):
                main([str(out), '--payoutresolver-only'])
            folder = out / 'r/gaze/payoutresolver'
            self.assertEqual(list(out.rglob('gnomod.toml')), [folder / 'gnomod.toml'])
            self.assertEqual(package_path(folder), REALMS + 'payoutresolver')
            self.assertFalse(list(out.rglob('*test.gno')))
            source = '\n'.join(p.read_text() for p in folder.glob('*.gno'))
            refs = set(re.findall(r'"(gno[.]land/[pr]/[^"\n]+)"', source))
            required = {REALMS + name for name in ('router', 'pamm', 'resolver', 'stateoracle')}
            self.assertLessEqual(required, refs)
            self.assertEqual(refs - set(self.order), {'gno.land/p/nt/avl/v0', 'gno.land/p/onbloc/uint256/v0'})
            with self.assertRaises(FileExistsError):
                stage(self.tree, payoutresolver_only=True)

    def test_payoutresolver_cannot_check_a_node(self):
        with TemporaryDirectory() as temp:
            out = Path(temp) / 'stage'
            with redirect_stderr(StringIO()), self.assertRaises(SystemExit) as error:
                main([str(out), '--payoutresolver-only', '--check-port', '26659'])
            self.assertEqual(error.exception.code, 2)
            self.assertFalse(out.exists())

    def test_refuses_wrong_chain_or_legacy_abi(self):
        self.node.chain = 'onyx-1'
        with self.assertRaisesRegex(ValueError, 'gaze-local'):
            check(self.node, self.tree, None)
        self.node.chain = 'gaze-local'
        self.node.version.pop('unifiedExecution')
        with self.assertRaisesRegex(ValueError, 'router ABI'):
            check(self.node, self.tree, None)
        self.node.version.update(unifiedExecution=True, pmrouterPath=REALMS.replace('/v3/', '/v2/') + 'pmrouter')
        with self.assertRaisesRegex(ValueError, 'router ABI'):
            check(self.node, self.tree, None)
        self.node.version['pmrouterPath'] = REALMS + 'pmrouter'
        self.node.actions['pmrouter'].remove('ReplaceOrder')
        with self.assertRaisesRegex(ValueError, 'ReplaceOrder'):
            check(self.node, self.tree, None)

    def test_refuses_extra_or_changed_source(self):
        self.node.extra = True
        with self.assertRaisesRegex(ValueError, 'unexpected source list'):
            check(self.node, self.tree, None)
        self.node.extra = False
        self.node.changed = True
        with self.assertRaisesRegex(ValueError, 'different source'):
            check(self.node, self.tree, None)

    def test_default_fee_does_not_imply_registration(self):
        self.node.registered = False
        with self.assertRaisesRegex(ValueError, 'unregistered'):
            check(self.node, self.tree, MARKET)
        self.node.registered = True
        self.node.fee = '31'
        with self.assertRaisesRegex(ValueError, 'fee mismatch'):
            check(self.node, self.tree, MARKET)
        with self.assertRaisesRegex(ValueError, 'market ID'):
            check(self.node, self.tree, 'bad-id')
