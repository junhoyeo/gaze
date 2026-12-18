#!/usr/bin/env python3
"""Exercise routed Polygon payout settlement on a fresh run.py gaze-local node.

Only disposable accounts derived from the public gnodev fixture are used. The header is a historical fixture, not
an independent attestation of Polygon finality. No external RPCs are needed.
"""
import argparse
import base64
import json
import re
import subprocess
from datetime import datetime
from pathlib import Path
from tempfile import TemporaryDirectory

from common import BUILD, ROOT, environment, realm_path
from mature_vault import trusted_events
from rpc import RPC, hash_hex, response_data
from seed import ACCOUNT, FIXTURE_SEED, FEE_RAW, GAS_WANTED, MAX_DEPOSIT
from verify import coins, included_fee, raw, receipt, storage_accounting


YES_CONDITION = '0xe51e725d61e0c9975386b8c024c12274ebe2441f750e4ab9d754d8251db36e85'
# Ed25519 with a public 32-zero-byte test seed over HeaderPayload(PolygonCTF).
PUBLIC_KEY = '3b6a27bcceb6a42d62a3a8d02a6f0d73653215771de243a63ac048a18b59da29'
SIGNATURE = ('5936fc69891a3c41d4ed41190ee8b32dd7e020dc93f56e7b990f0cd64b3b9891'
             '4dba9aed420ddeabc2d8340d6226997c14cad08a02cd2929e9d4aa9b0e3dcf04')


def polygon_ctf():
    source = (ROOT / 'p/gaze/mpt/proofs/proofs.gno').read_text()
    snapshot = source.split('var PolygonCTF = Snapshot{', 1)[1].split('\n}', 1)[0]
    chain, block, timestamp, root = re.findall(r'(?:ChainId|BlockNumber|Timestamp|StateRoot):\s+"?([0-9a-fx]+)', snapshot)
    # Snapshot stores the account, slot keys, then six proofs in pairs (YES, NO, open).
    arrays = [re.findall(r'"(0x[0-9a-f]+)"', s) for s in re.findall(r'\[\]string\{([^{}]*)\}', snapshot)]
    account, keys, numerator, denominator, *_ = arrays
    return [chain, block, timestamp, root], keys[:2], [','.join(nodes) for nodes in (account, numerator, denominator)]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--rpc', default='http://127.0.0.1:26657')
    parser.add_argument('--output', type=Path, default=BUILD / 'payout-evidence')
    args = parser.parse_args()
    if not re.fullmatch(r'http://(?:127\.0\.0\.1|localhost|\[::1\]):[0-9]{1,5}/?', args.rpc):
        raise ValueError('the public fixture is restricted to loopback HTTP nodes')
    rpc = RPC(args.rpc.rstrip('/').replace('localhost', '127.0.0.1'), args.output)
    status = rpc.call('status', {}, 'status')
    if status['node_info']['network'] != 'gaze-local':
        raise ValueError('expected chain gaze-local')
    now = int(datetime.fromisoformat(status['sync_info']['latest_block_time'].replace('Z', '+00:00')).timestamp())
    with TemporaryDirectory(dir=BUILD) as home:
        run(rpc, home, now)


def run(rpc, home, now):
    key, env = str(BUILD / 'bin/gnokey'), environment()
    subprocess.run([key, 'add', '-recover', '-nobackup', '-home', home, '-insecure-password-stdin', 'fixture'],
                   input=FIXTURE_SEED + '\n\n\n', capture_output=True, text=True, env=env, check=True)
    subprocess.run([key, 'add', '-recover', '-account', '1', '-nobackup', '-home', home,
                    '-insecure-password-stdin', 'maker'], input=FIXTURE_SEED + '\n\n\n',
                   capture_output=True, text=True, env=env, check=True)
    listing = subprocess.check_output([key, 'list', '-home', home], text=True, env=env)
    transactions = {}
    maker, = set(re.findall(r'\bg1[02-9ac-hj-np-z]{38}\b', listing)) - {ACCOUNT}

    def sign(name, message, signer='fixture', error=None):
        command = [key, 'maketx', *message,
                   '-home', home, '-remote', rpc.url, '-chainid', 'gaze-local', '-gas-fee', FEE_RAW + 'ugnot',
                   '-gas-wanted', GAS_WANTED,
                   '-broadcast', '-simulate', 'skip', '-insecure-password-stdin', signer]
        result = subprocess.run(command, input='\n', capture_output=True, text=True, env=env, timeout=180)
        log = rpc.output / (name + '.log')
        log.write_text(result.stdout + result.stderr)
        match = re.search(r'^TX HASH:\s+(\S+)', result.stdout + result.stderr, re.M)
        if not match:
            raise RuntimeError('missing included transaction hash; inspect ' + str(log))
        digest = hash_hex(match.group(1))
        tx = rpc.transaction(digest, name + '-tx')
        execution = tx['tx_result']['ResponseBase']
        if error:
            if execution['Error'] is None or error not in (execution.get('Log') or ''):
                raise AssertionError('expected on-chain refusal: ' + error + '; inspect ' + str(log))
        elif result.returncode or execution['Error'] is not None:
            raise RuntimeError('execution failed; inspect ' + str(log))
        transactions[name] = {'hash': digest, 'height': tx['height'], 'expectedError': error}
        print(name, digest, 'height', tx['height'], flush=True)
        return tx

    def call(name, realm, function, arguments, send=0, error=None, signer='fixture'):
        message = ['call', '-pkgpath', realm_path(realm), '-func', function, '-max-deposit', MAX_DEPOSIT + 'ugnot']
        for arg in arguments:
            message += ['-args', str(arg).lower() if isinstance(arg, bool) else str(arg)]
        if send:
            message += ['-send', str(send) + 'ugnot']
        return sign(name, message, signer, error)

    def query(name, realm, expression):
        data = base64.b64encode((realm_path(realm) + '.' + expression).encode()).decode()
        return response_data(rpc.call('abci_query', {'path': 'vm/qeval', 'data': data, 'height': '0', 'prove': False}, name)).strip()

    def balance(name):
        result = rpc.call('abci_query', {'path': 'bank/balances/' + ACCOUNT, 'data': '', 'height': '0', 'prove': False}, name)
        return coins(json.loads(response_data(result)))

    header, slots, proofs = polygon_ctf()
    chain, block, timestamp, root = header
    assert chain == '137'
    assert query('signatures', 'stateoracle', 'RequireSignature()') == b'(true bool)'
    assert query('empty-slots', 'stateoracle', 'SlotCount()') == b'(0 int)', 'start a fresh node'
    assert query('header-before', 'stateoracle', f'HasHeader({chain},{block})') == b'(false bool)', 'start a fresh node'
    deadline = now + 1800
    tx = call('create', 'payoutresolver', 'CreatePayoutMarket',
              ['Native payout fixture', YES_CONDITION, block, 10**18, now + 7 * 86400, True])
    created, = trusted_events(tx, realm_path('payoutresolver'), 'RoutedPayoutCreated')
    assert created['requester'] == ACCOUNT and created['conditionId'] == YES_CONDITION
    market = created['marketId']
    mid, actor = json.dumps(market), f'address("{ACCOUNT}")'

    def position(name):
        return rpc.view('FrontendPositionJSON', f'{mid},{actor}', name)

    initial = rpc.view('FrontendMarketJSON', mid, 'empty-market')
    assert initial['bootstrapped'] and initial['open'] and initial['feeId'] == '30'
    assert initial['creator'] == initial['resolver'] != ACCOUNT
    assert created['blockNumberMin'] == block and created['threshold'] == str(10**18)
    assert initial['reserveYesRaw'] == initial['reserveNoRaw'] == '0'
    assert query('order-registration', 'pmrouter', f'IsRegistered({mid})') == b'(true bool)'
    pool, vault = 1_000_000_000, 1_000_000
    call('liquidity', 'router', 'ProvideLiquidity',
         [market, pool + vault, vault, vault, 0, pool, pool, ACCOUNT, deadline], pool + vault)
    seeded = rpc.view('FrontendMarketJSON', mid, 'seeded-market')
    assert seeded['reserveYesRaw'] == seeded['reserveNoRaw'] == str(pool)
    assert seeded['vaultYesRaw'] == seeded['vaultNoRaw'] == str(vault)
    # Independent maker supplies both books. The taker must also use the AMM.
    sign('fund-maker', ['send', '-to', maker, '-send', '2000000000ugnot'])
    call('split', 'pamm', 'Split', [market, 3_000_000, maker], 3_000_000, signer='maker')
    call('pool-ask', 'orderbook', 'DepositShares', [market, True, 1_000_000, 4100, maker], signer='maker')
    ask = call('individual-ask', 'pmrouter', 'MakeOrder',
               [market, True, False, 2_000_000, 600_000, deadline, True, maker], signer='maker')
    order, = trusted_events(ask, realm_path('pmrouter'), 'OrderPlaced')
    before = position('before-buy')
    assert before['walletYesRaw'] == before['walletNoRaw'] == '0'
    spend = 11_010_000
    quote = rpc.view('QuoteBuyUnifiedJSON', f'{mid},true,{spend},9999,{actor},{actor},false,{deadline}', 'buy-quote')
    minimum = raw(quote['desiredSharesRaw']) * 99 // 100
    tx = call('buy', 'router', 'BuyUnified', [market, True, spend, minimum, 9999, ACCOUNT, False, deadline], spend)
    trade = receipt(tx, transactions['buy']['hash'])
    shares = trade['desiredSharesRaw']
    assert trade['marketId'] == market and trade['account'] == trade['recipient'] == ACCOUNT and trade['buyYes']
    assert trade['refundRaw'] == '0' and raw(shares) >= minimum > 0
    assert trade['bookFills'] == quote['bookFills']
    assert [(fill['venue'], fill['orderHash'], fill['sharesRaw'], fill['collateralRaw']) for fill in trade['bookFills']] == [
        ('orders', order['orderHash'], '2000000', '600000'), ('book', '', '1000000', '410000')]
    assert {'venue': 'amm', 'sharesRaw': str(raw(shares) - 3_000_000), 'collateralRaw': '10000000'} in trade['routes']
    assert position('after-buy')['walletYesRaw'] == shares

    call('register', 'stateoracle', 'RegisterRelayer', [ACCOUNT, PUBLIC_KEY])
    call('bad-signature', 'stateoracle', 'SubmitHeader', [chain, block, int(timestamp) + 1, root, SIGNATURE],
         error='header signature does not verify')
    tx = call('header', 'stateoracle', 'SubmitHeader', header + [SIGNATURE])
    submitted, = trusted_events(tx, realm_path('stateoracle'), 'HeaderSubmitted')
    assert [submitted[k] for k in ('chainId', 'blockNumber', 'timestamp', 'stateRoot')] == header

    # A valid denominator followed by a borrowed numerator must roll back the first slot too.
    account, numerator, denominator = proofs
    call('bad-proof', 'payoutresolver', 'ResolvePayoutFromStateOracle',
         [market, block, account, denominator, denominator], error='storage proof does not verify against the header')
    assert query('rolled-back-slots', 'stateoracle', 'SlotCount()') == b'(0 int)'
    pending = rpc.view('FrontendMarketJSON', mid, 'after-bad-proof')
    assert pending['open'] and not pending['resolved'] and position('still-held')['walletYesRaw'] == shares
    tx = call('resolve', 'payoutresolver', 'ResolvePayoutFromStateOracle', [market, block, account, numerator, denominator])
    verified = trusted_events(tx, realm_path('stateoracle'), 'SlotVerified')
    assert sorted((v['slot'], v['value']) for v in verified) == sorted((slot, '1') for slot in slots)
    resolved, = trusted_events(tx, realm_path('payoutresolver'), 'RoutedPayoutResolved')
    assert resolved['marketId'] == market and resolved['blockNumber'] == block and resolved['outcome'] == 'true'
    settled = rpc.view('FrontendMarketJSON', mid, 'settled-market')
    assert not settled['open'] and settled['resolved'] and settled['outcome']
    call('replay', 'payoutresolver', 'ResolvePayoutFromStateOracle',
         [market, block, account, numerator, denominator], error='market already settled')
    assert position('before-claim')['redeemableNetRaw'] == shares
    bank = balance('coins-before')
    tx = call('claim', 'pamm', 'Claim', [market, ACCOUNT])
    claimed, = trusted_events(tx, realm_path('pamm'), 'Claimed')
    assert claimed['marketId'] == market and claimed['to'] == ACCOUNT and claimed['payout'] == claimed['shares'] == shares
    fee = included_fee(tx, transactions['claim']['hash'])
    storage = storage_accounting(tx['tx_result']['ResponseBase']['Events'])
    net = raw(shares) - raw(fee['gasFeeRaw']) - raw(storage['storageDepositsRaw']) + raw(storage['storageRefundsRaw'])
    assert balance('coins-after') - bank == net
    final = position('after-claim')
    assert final['walletYesRaw'] == final['walletNoRaw'] == final['redeemableNetRaw'] == '0'
    summary = {'verified': True, 'marketId': market, 'conditionId': YES_CONDITION, 'blockNumber': block,
               'payoutRaw': shares, 'netBalanceChangeRaw': str(net), 'routes': trade['routes'],
               'realm': realm_path('payoutresolver'), 'transactions': transactions}
    (rpc.output / 'summary.json').write_text(json.dumps(summary, indent=2) + '\n')
    print('Verified YES payout:', shares, 'ugnot; evidence:', rpc.output)


if __name__ == '__main__':
    main()
