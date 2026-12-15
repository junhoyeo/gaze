"""Offline regressions using captured native bytes and accounting records."""
import base64
import copy
import hashlib
import json
from pathlib import Path
import tempfile
import unittest

from common import source_digest
from rpc import hash_hex
from verify import coins, included_fee, storage_accounting, verify

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
FIXTURES = json.loads((HERE/'testdata/native-fee-transactions.json').read_text())['transactions']


def codec_vector(data):
    """Parser-only vector: not a signed or executed chain transaction."""
    value = {'tx': base64.b64encode(data).decode(), 'hash': hashlib.sha256(data).hexdigest().upper()}
    return value, value['hash']


class SourceBindingTests(unittest.TestCase):
    def test_namespaced_module_and_local_paths_bind_the_same_digest(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            with self.assertRaises(ValueError):
                source_digest(root)
            files = {}
            for kind in ('p', 'r'):
                directory = root / kind / 'gaze' / 'demo'
                directory.mkdir(parents=True)
                module = f'gno.land/{kind}/owner/gaze/demo'
                (directory / 'gnomod.toml').write_text(f'module = "{module}"\n')
                (directory / 'demo.gno').write_text('package demo\n')
                (directory / 'demo_test.gno').write_text('test only')
                files[module + '/demo.gno'] = (f'{kind}/gaze/demo/demo.gno', b'package demo\n')
            checked = {}
            def check(path, relative, data):
                checked[path] = (relative, data)
            digest = source_digest(root, check)
            self.assertEqual(checked, files)
            self.assertEqual(digest, source_digest(root))
            (root / 'r/gaze/demo/demo.gno').write_text('package demo\nvar n int\n')
            self.assertNotEqual(digest, source_digest(root))


class VerifierTests(unittest.TestCase):
    def test_bank_balances_are_canonical_nonnegative_native_coins(self):
        self.assertEqual(coins(''), 0)
        self.assertEqual(coins('0ugnot'), 0)
        self.assertEqual(coins('9007199254740993ugnot'), 9007199254740993)
        for value in ('-1ugnot', '01ugnot', '1.0ugnot', '9223372036854775808ugnot'):
            with self.subTest(value=value), self.assertRaises(ValueError):
                coins(value)

    def test_fees_from_actual_signed_bytes_on_both_runtimes(self):
        for name, transaction in FIXTURES.items():
            with self.subTest(name=name):
                fee = included_fee(transaction, hash_hex(transaction['hash']))
                self.assertEqual(fee['gasFeeRaw'], transaction['expectedGasFeeRaw'])
                self.assertEqual(fee['gasWantedRaw'], transaction['expectedGasWantedRaw'])

    def test_fee_decoder_reads_each_transaction_independently(self):
        original = FIXTURES['9956370-sell']
        data = base64.b64decode(original['tx'])
        self.assertEqual(data.count(b'1000000ugnot'), 1)
        # Change only the fee in a parser vector. Its signature is deliberately
        # not treated as valid execution evidence by this decoder-only test.
        vector, tx_hash = codec_vector(data.replace(b'1000000ugnot', b'1500000ugnot'))
        self.assertEqual(included_fee(vector, tx_hash)['gasFeeRaw'], '1500000')
        self.assertEqual(included_fee(original, hash_hex(original['hash']))['gasFeeRaw'], '1000000')

    def test_hash_mismatch_is_rejected(self):
        transaction = copy.deepcopy(FIXTURES['9956370-buy'])
        transaction['tx'] = transaction['tx'][:-4] + 'AAAA'
        with self.assertRaisesRegex(ValueError, 'match the hash'):
            included_fee(transaction, hash_hex(transaction['hash']))

    def test_malformed_fee_encodings_are_rejected(self):
        actual = base64.b64decode(FIXTURES['9956370-buy']['tx'])
        vectors = [actual+b'\x12\x00', actual[:-1], b'\x12\x03\x08\x80\x00', b'\x12\x0b\x08'+b'\xff'*10]
        for data in vectors:
            with self.subTest(data=data[:10].hex()):
                value, tx_hash = codec_vector(data)
                with self.assertRaises(ValueError):
                    included_fee(value, tx_hash)

    def test_storage_unlock_refunds_remain_separate_from_trade_proceeds(self):
        events = [
            {'@type':'/tm.StorageDepositEvent', 'fee_delta':'100ugnot'},
            {'@type':'/tm.StorageUnlockEvent', 'fee_refund':'974400ugnot', 'refund_withheld':False},
            {'@type':'/tm.StorageUnlockEvent', 'fee_refund':'200000ugnot', 'refund_withheld':True},
        ]
        self.assertEqual(storage_accounting(events), {'storageDepositsRaw':'100', 'storageRefundsRaw':'974400'})
        events[1].pop('refund_withheld')  # Amino's omitted false scalar.
        self.assertEqual(storage_accounting(events)['storageRefundsRaw'], '974400')
        events[1]['refund_withheld'] = 'false'
        with self.assertRaises(ValueError):
            storage_accounting(events)

    def test_requested_fee_does_not_override_included_fees(self):
        record = json.loads((ROOT/'docs/evidence/2026-12-14-pinned-live-native.json').read_text())
        with tempfile.TemporaryDirectory(prefix='gaze-verifier-') as directory:
            destination = Path(directory)
            def save(name, value):
                (destination/(name+'.json')).write_text(json.dumps(value))
            def query(value):
                return {'result':{'response':{'ResponseBase':{'Error':None, 'Data':base64.b64encode(json.dumps(value).encode()).decode()}}}}
            summary = {key:record[key] for key in ('marketId','account','before','afterBuy','afterSell','reloaded')}
            summary.update(buyHash=record['buy']['hash'], sellHash=record['sell']['hash'], feeRaw='7')
            save('summary', summary)
            for action in ('buy','sell'):
                evidence = record[action]
                transaction = {key:FIXTURES['9956370-'+action][key] for key in ('hash','tx')}
                transaction.update(height=evidence['height'], tx_result={
                    'GasWanted':evidence['gasWantedRaw'], 'GasUsed':evidence['gasUsedRaw'],
                    'ResponseBase':{'Error':None, 'Events':[
                        {'type':'TradeReceipt','pkg_path':'gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router',
                         'attrs':[{'key':'receipt','value':json.dumps(evidence['receipt'])}]},
                        *evidence['storageCharges'],
                    ]},
                })
                save(action+'-tx', {'result':transaction})
            for name, value in record['coinQueries'].items():
                save(name, query(value))
            for side in ('yes','no'):
                typed = {'results':[{'T':{'@type':'/gno.PrimitiveType','value':'16'},
                                     'V':{'@type':'/gno.StringValue','value':record['independentTokenBalances'][side+'Raw']}}]}
                save('independent-'+side+'-balance', query(typed))
            result = verify(destination)
            self.assertTrue(result['verified'])
            self.assertEqual(result['buyFee']['gasFeeRaw'], '1000000')
            self.assertEqual(result['sellFee']['gasFeeRaw'], '1000000')
            self.assertEqual(result['buyChainChargesRaw'], record['verification']['buyChainChargesRaw'])
            self.assertEqual(result['sellChainChargesRaw'], record['verification']['sellChainChargesRaw'])


if __name__ == '__main__':
    unittest.main()
