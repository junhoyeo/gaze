#!/usr/bin/env python3
"""Exercise native maker, recipient, vault and settlement APIs on a local node.

Run seed.py first. Both signing keys are deterministic public development
fixtures; this script refuses remote endpoints and any chain but gaze-local.
It does not accelerate chain time or claim elapsed-cooldown acceptance.
"""
import argparse
import json
import re
import subprocess
import time
from pathlib import Path
from urllib.parse import urlparse

from common import BUILD, ROOT, environment, toolchain, realm_path
from rpc import RPC, hash_hex, response_data, text_view
from seed import ACCOUNT, FIXTURE_SEED, FEE_RAW, GAS_WANTED, MAX_DEPOSIT


def cli_share_balance(output):
    payloads = re.findall(r'^data: (.+)$', output, re.M)
    if len(payloads) != 1:
        raise ValueError('expected one gnokey query data payload')
    values = json.loads(payloads[0])['results']
    if len(values) != 1 or values[0]['V']['@type'] != '/gno.StringValue':
        raise ValueError('expected one gnokey typed string balance')
    value = values[0]['V']['value']
    if not isinstance(value, str) or not re.fullmatch(r'0|[1-9]\d*', value):
        raise ValueError('gnokey returned a noncanonical share balance')
    return value


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--rpc', default='http://127.0.0.1:26657')
    parser.add_argument('--output', type=Path, default=BUILD / 'lifecycle-evidence')
    args = parser.parse_args()
    endpoint = urlparse(args.rpc)
    if endpoint.scheme != 'http' or endpoint.hostname not in ('127.0.0.1', 'localhost', '::1'):
        raise ValueError('public fixture keys may only sign against local HTTP nodes')
    revision = subprocess.check_output(['git', '-C', str(ROOT), 'rev-parse', 'HEAD'], text=True).strip()
    if subprocess.check_output(['git', '-C', str(ROOT), 'status', '--porcelain'], text=True).strip():
        raise ValueError('commit protocol changes before lifecycle acceptance')
    manifest = json.loads((BUILD / 'deployment.json').read_text())
    if manifest['protocolRevision'] != revision or manifest['rpcUrl'].rstrip('/') != args.rpc.rstrip('/'):
        raise ValueError('seed a manifest for this exact checkout and endpoint first')
    data, env = toolchain(), environment()
    rpc = RPC(args.rpc, args.output)
    status = rpc.call('status', {}, 'status')
    if status['node_info']['network'] != 'gaze-local':
        raise ValueError('the fixture is restricted to chain gaze-local')
    if rpc.view('FrontendVersionJSON', '', 'abi').get('abi') != 'gauge-live-v1':
        raise ValueError('unexpected frontend ABI')
    anchor = rpc.call('block', {'height': manifest['anchor']['height']}, 'anchor')
    if hash_hex(anchor['block_meta']['block_id']['hash']) != manifest['anchor']['blockHash']:
        raise ValueError('the node was reset after seeding')

    key = str(BUILD / 'bin/gnokey')
    buyer = {'address': ACCOUNT, 'name': 'gaze-fixture', 'home': BUILD / 'fixture-keys'}
    maker_home = BUILD / 'lifecycle-maker-keys'
    if not maker_home.exists():
        maker_home.mkdir(parents=True)
        subprocess.run([key, 'add', '-recover', '-account', '1', '-nobackup', '-home', str(maker_home),
                        '-insecure-password-stdin', 'gaze-maker'], input=FIXTURE_SEED + '\n\n\n',
                       text=True, capture_output=True, check=True, env=env)
    listing = subprocess.check_output([key, 'list', '-home', str(maker_home)], text=True, env=env)
    addresses = set(re.findall(r'\bg1[02-9ac-hj-np-z]{38}\b', listing))
    if len(addresses) != 1 or ACCOUNT in addresses:
        raise ValueError('expected one distinct public HD fixture account')
    maker = {'address': addresses.pop(), 'name': 'gaze-maker', 'home': maker_home}
    transactions, checks = [], []

    def sign(name, actor, arguments, expected_error=None):
        command = [key, 'maketx'] + arguments + ['-home', str(actor['home']), '-remote', args.rpc,
                   '-chainid', 'gaze-local', '-gas-fee', FEE_RAW + 'ugnot', '-gas-wanted', GAS_WANTED,
                   '-broadcast', '-simulate', 'skip', '-insecure-password-stdin', actor['name']]
        run = subprocess.run(command, input='\n', text=True, capture_output=True, env=env, timeout=180)
        log = run.stdout + run.stderr
        (args.output / (name + '.log')).write_text(log)
        found = re.search(r'^TX HASH:\s+(\S+)', log, re.M)
        if not found:
            raise RuntimeError(name + ' did not return an included transaction hash; inspect its log')
        digest = hash_hex(found.group(1))
        result = rpc.transaction(digest, name + '-tx')
        execution = result['tx_result']['ResponseBase']
        if expected_error:
            if execution['Error'] is None or expected_error.lower() not in (execution.get('Log') or '').lower():
                raise AssertionError(name + ' did not fail with the expected on-chain restriction')
        elif run.returncode or execution['Error'] is not None:
            raise RuntimeError(name + ' failed; inspect ' + str(args.output / (name + '.log')))
        transactions.append({'name': name, 'caller': actor['address'], 'hash': digest,
                             'height': str(result['height']), 'executionSucceeded': execution['Error'] is None,
                             'expectedError': expected_error})
        print(name, digest, 'height', result['height'], flush=True)
        return log, result

    def call(name, actor, realm, function, arguments, send=0, expected_error=None):
        native = ['call', '-pkgpath', realm_path(realm), '-func', function,
                  '-max-deposit', MAX_DEPOSIT + 'ugnot']
        for arg in arguments:
            native += ['-args', str(arg).lower() if isinstance(arg, bool) else str(arg)]
        if send:
            native += ['-send', str(send) + 'ugnot']
        return sign(name, actor, native, expected_error)

    def expect(condition, description):
        if not condition:
            raise AssertionError(description)
        checks.append(description)

    def coins(actor, name):
        result = rpc.call('abci_query', {'path': 'bank/balances/' + actor['address'], 'data': '',
                          'height': '0', 'prove': False}, name)
        encoded = json.loads(response_data(result))
        if not isinstance(encoded, str) or not re.fullmatch(r'(0|[1-9][0-9]*)ugnot', encoded):
            raise ValueError('expected one exact native balance')
        return int(encoded[:-5])

    def verify_payout(name, actor, before, result, expected):
        storage = 0
        for event in result['tx_result']['ResponseBase']['Events'] or []:
            if event.get('@type') == '/tm.StorageDepositEvent':
                raw = event['fee_delta']
                if not re.fullmatch(r'-?[0-9]+ugnot', raw):
                    raise ValueError('unsupported storage charge')
                storage += int(raw[:-5])
            elif event.get('@type') == '/tm.StorageUnlockEvent':
                raw = event['fee_refund']
                if not re.fullmatch(r'[0-9]+ugnot', raw) or not isinstance(event.get('refund_withheld'), bool):
                    raise ValueError('unsupported storage refund')
                if not event['refund_withheld']:
                    storage -= int(raw[:-5])
        after = coins(actor, name + '-coins-after')
        expect(after - before == expected - int(FEE_RAW) - storage,
               name + ' bank change reconciles payout, signed gas fee and storage charges')

    sign('fund-maker', buyer, ['send', '-to', maker['address'], '-send', '2000000000ugnot'])
    deadline = int(time.time()) + 1800
    log, _ = call('bootstrap-lifecycle', buyer, 'router', 'BootstrapMarket',
                  ['Gaze Live native lifecycle', ACCOUNT, deadline + 7 * 86400, True, '30', 1000000000, ACCOUNT], 1000000000)
    market = re.findall(r'^\("([a-f0-9]{64})" string\)$', log, re.M)[0]
    market_arg = json.dumps(market)

    def position(actor, name):
        return rpc.view('FrontendPositionJSON', market_arg + ',address(' + json.dumps(actor['address']) + ')', name)

    def book(position, is_bid, is_yes, price):
        matches = [item for item in position['book'] if item['isBid'] == is_bid and
                   item['isYes'] == is_yes and item['priceBps'] == price]
        return matches[0] if matches else {'remainingRaw': '0', 'claimableRaw': '0'}

    def receipt(result):
        found = []
        for event in result['tx_result']['ResponseBase']['Events'] or []:
            if event.get('type') == 'TradeReceipt' and event.get('pkg_path') == realm_path('router'):
                found += [json.loads(attr['value']) for attr in event['attrs'] if attr['key'] == 'receipt']
        expect(len(found) == 1, 'one trusted TradeReceipt exists for transaction ' + result['hash'])
        return found[0]

    call('split-buyer', buyer, 'pamm', 'Split', [market, 40000000, ACCOUNT], 40000000)
    p = position(buyer, 'buyer-after-split')
    expect(p['walletYesRaw'] == p['walletNoRaw'] == '40000000', 'split credits both wallet outcomes exactly')
    before = coins(buyer, 'merge-coins-before')
    _, tx = call('merge-buyer', buyer, 'pamm', 'Merge', [market, 10000000, ACCOUNT])
    verify_payout('merge', buyer, before, tx, 10000000)
    p = position(buyer, 'buyer-after-merge')
    expect(p['walletYesRaw'] == p['walletNoRaw'] == '30000000', 'merge burns the requested complete sets')
    call('split-maker', maker, 'pamm', 'Split', [market, 10000000, maker['address']], 10000000)

    call('ask-deposit', maker, 'orderbook', 'DepositShares', [market, True, 4000000, 4000, maker['address']])
    _, tx = call('ask-partial-buy', buyer, 'router', 'BuyWithPolicy',
                 [market, True, 1000000, 2500000, 4000, ACCOUNT, False, deadline], 1000000)
    r = receipt(tx)
    expect(r['routes'][0]['collateralRaw'] == '1000000' and r['routes'][0]['sharesRaw'] == '2500000',
           'partial ask fill uses the pooled book with exact collateral and shares')
    p = book(position(maker, 'maker-after-ask-fill'), False, True, 4000)
    expect(p['remainingRaw'] == '1500000' and p['claimableRaw'] == '1000000', 'ask reports remaining shares and collateral proceeds')
    before = coins(maker, 'ask-claim-coins-before')
    _, tx = call('ask-claim', maker, 'orderbook', 'ClaimProceeds', [market, True, 4000, maker['address']])
    verify_payout('ask-claim', maker, before, tx, 1000000)
    expect(book(position(maker, 'maker-after-ask-claim'), False, True, 4000)['claimableRaw'] == '0', 'ask proceeds claim clears the pending amount')
    call('ask-migrate', maker, 'orderbook', 'MigrateAskPosition', [market, True, 4000, 6000, 0, maker['address']])
    expect(book(position(maker, 'maker-after-ask-migrate'), False, True, 6000)['remainingRaw'] == '1500000', 'ask migration moves all remaining shares')
    call('ask-final-buy', buyer, 'router', 'BuyWithPolicy', [market, True, 900000, 1500000, 6000, ACCOUNT, False, deadline], 900000)
    before = coins(maker, 'ask-exit-coins-before')
    _, tx = call('ask-depleted-exit', maker, 'orderbook', 'ExitDepletedAskPool', [market, True, 6000, maker['address']])
    verify_payout('ask-exit', maker, before, tx, 900000)
    p = book(position(maker, 'maker-after-ask-exit'), False, True, 6000)
    expect(p['remainingRaw'] == p['claimableRaw'] == '0', 'depleted ask exit pays final proceeds')
    call('ask-withdraw-deposit', maker, 'orderbook', 'DepositShares', [market, False, 2000000, 4500, maker['address']])
    call('ask-withdraw', maker, 'orderbook', 'WithdrawFromPool', [market, False, 4500, 0, maker['address']])
    expect(position(maker, 'maker-after-ask-withdraw')['walletNoRaw'] == '10000000', 'zero ask withdrawal returns every remaining share')

    call('bid-deposit', maker, 'orderbook', 'CreateBidPool', [market, 2000000, True, 5000, maker['address']], 2000000)
    _, tx = call('bid-fill-sale', buyer, 'router', 'SellWithSweep', [market, True, 2000000, 1000000, 5000, ACCOUNT, deadline])
    r = receipt(tx)
    expect(r['collateralOutRaw'] == '1000000' and r['routes'][0]['sharesRaw'] == '2000000', 'native sell consumes the bid at its pooled price')
    p = book(position(maker, 'maker-after-bid-fill'), True, True, 5000)
    expect(p['remainingRaw'] == '1000000' and p['claimableRaw'] == '2000000', 'bid reports acquired outcome shares separately from collateral')
    call('bid-claim', maker, 'orderbook', 'ClaimBidShares', [market, True, 5000, maker['address']])
    expect(position(maker, 'maker-after-bid-claim')['walletYesRaw'] == '8000000', 'partial bid claim returns acquired shares while escrow remains')
    call('bid-final-sale', buyer, 'router', 'SellWithSweep', [market, True, 2000000, 1000000, 5000, ACCOUNT, deadline])
    call('bid-depleted-exit', maker, 'orderbook', 'ExitDepletedBidPool', [market, True, 5000, maker['address']])
    expect(position(maker, 'maker-after-bid-exit')['walletYesRaw'] == '10000000', 'bid claim returns acquired YES to the maker wallet')
    call('bid-migrate-deposit', maker, 'orderbook', 'CreateBidPool', [market, 1000000, False, 4000, maker['address']], 1000000)
    call('bid-migrate', maker, 'orderbook', 'MigrateBidPosition', [market, False, 4000, 4500, 0, maker['address']])
    expect(book(position(maker, 'maker-after-bid-migrate'), True, False, 4500)['remainingRaw'] == '1000000', 'bid migration retains unspent collateral')
    before = coins(maker, 'bid-withdraw-coins-before')
    _, tx = call('bid-withdraw', maker, 'orderbook', 'WithdrawFromBidPool', [market, False, 4500, 0, maker['address']])
    verify_payout('bid-withdraw', maker, before, tx, 1000000)
    expect(book(position(maker, 'maker-after-bid-withdraw'), True, False, 4500)['remainingRaw'] == '0', 'zero bid withdrawal releases all unspent collateral')

    # Cross both books in each direction, with different best venues. The maker
    # starts and ends with the same inventory, preserving the redemption check.
    address_arg = 'address(' + json.dumps(ACCOUNT) + ')'
    maker_address = maker['address']

    def order_hash(log):
        match = re.search(r'^\("([a-f0-9]{64})" string\)$', log, re.M)
        if not match:
            raise ValueError('missing individual order hash')
        return match.group(1)

    def verify_route(transaction, quote, expected, label):
        actual = receipt(transaction)
        expect(quote['bookFills'] == actual['bookFills'] and quote['routes'] == actual['routes'],
               label + ' quote and receipt agree on every fill and allocation')
        fills = [(leg['venue'], leg['orderHash'], int(leg['sharesRaw']), int(leg['collateralRaw']))
                 for leg in actual['bookFills']]
        expect(fills == expected and not actual['bookTruncated'], label + ' prices and venue order match')

    call('unified-ask-pool', maker, 'orderbook', 'DepositShares', [market, True, 1000000, 4100, maker_address])
    log, _ = call('unified-ask', maker, 'pmrouter', 'MakeOrder',
                  [market, True, False, 2000000, 600000, deadline, True, maker_address])
    ask = order_hash(log)
    buy_quote = rpc.view('QuoteBuyUnifiedJSON', ','.join([market_arg, 'true', '1010000', '4100',
                         address_arg, address_arg, 'false', str(deadline)]), 'unified-buy-quote')
    expect(buy_quote['desiredSharesRaw'] == '3000000', 'unified quote includes both asks')
    buy = [market, True, 1010000, 3000000, 4100, ACCOUNT, False, deadline]
    before_buy = position(buyer, 'unified-before-buy')
    call('unified-slippage', buyer, 'router', 'BuyUnified', buy[:3] + [3000001] + buy[4:],
         1010000, expected_error='insufficient output')
    expect(position(buyer, 'unified-after-revert')['walletYesRaw'] == before_buy['walletYesRaw'],
           'failed minimum output leaves taker holdings unchanged')
    _, tx = call('unified-buy', buyer, 'router', 'BuyUnified', buy, 1010000)
    verify_route(tx, buy_quote, [('orders', ask, 2000000, 600000), ('book', '', 1000000, 410000)], 'buy')
    expect(int(position(buyer, 'unified-after-buy')['walletYesRaw']) == int(before_buy['walletYesRaw']) + 3000000,
           'unified buy delivers both fills exactly once')
    before = coins(maker, 'unified-ask-before-claim')
    _, tx = call('unified-ask-claim', maker, 'pmrouter', 'ClaimProceeds', [ask, maker_address])
    verify_payout('unified-ask', maker, before, tx, 600000)
    before = coins(maker, 'unified-pool-before-claim')
    _, tx = call('unified-ask-exit', maker, 'orderbook', 'ExitDepletedAskPool', [market, True, 4100, maker_address])
    verify_payout('unified-pool', maker, before, tx, 410000)

    call('unified-bid-pool', maker, 'orderbook', 'CreateBidPool', [market, 600000, True, 6000, maker_address], 600000)
    log, _ = call('unified-bid', maker, 'pmrouter', 'MakeOrder',
                  [market, True, True, 3000000, 1500000, deadline, True, maker_address], 1500000)
    bid = order_hash(log)
    sell_quote = rpc.view('QuoteSellUnifiedJSON', ','.join([market_arg, 'true', '3000000', '5000',
                          address_arg, address_arg, str(deadline)]), 'unified-sale-quote')
    before = coins(buyer, 'unified-before-sale')
    _, tx = call('unified-sell', buyer, 'router', 'SellUnified', [market, True, 3000000, 1600000, 5000, ACCOUNT, deadline])
    verify_route(tx, sell_quote, [('book', '', 1000000, 600000), ('orders', bid, 2000000, 1000000)], 'sell')
    verify_payout('unified-taker', buyer, before, tx, 1600000)
    call('unified-bid-exit', maker, 'orderbook', 'ExitDepletedBidPool', [market, True, 6000, maker_address])
    call('unified-stale-reprice', maker, 'pmrouter', 'ReplaceOrder', [bid, 1000000, 550000, deadline, True, 1500000],
         expected_error='escrow changed')
    log, _ = call('unified-reprice', maker, 'pmrouter', 'ReplaceOrder', [bid, 1000000, 550000, deadline, True, 500000], 50000)
    replaced = order_hash(log)
    expect(replaced != bid, 'replacing a partial bid loses the previous order priority')
    before = coins(maker, 'unified-before-cancel')
    _, tx = call('unified-cancel', maker, 'pmrouter', 'CancelOrder', [replaced, maker_address])
    verify_payout('unified-cancel', maker, before, tx, 550000)
    call('unified-bid-claim', maker, 'pmrouter', 'ClaimProceeds', [bid, maker_address])
    expect(position(maker, 'unified-maker-after-claim')['walletYesRaw'] == '10000000',
           'replacing a partial bid preserves its filled shares under the original hash')
    expect(position(buyer, 'unified-after-sale')['walletYesRaw'] == before_buy['walletYesRaw'],
           'unified buy and sale reconcile both order books against the original wallet')

    call('split-to-recipient', buyer, 'pamm', 'Split', [market, 1000000, maker['address']], 1000000)
    p = position(maker, 'maker-after-recipient-split')
    expect(p['walletYesRaw'] == p['walletNoRaw'] == '11000000', 'native split credits the distinct recipient')
    call('mint-and-vault', buyer, 'router', 'MintAndVaultWithDeadline', [market, 2000000, True, ACCOUNT, deadline], 2000000)
    before_lock = position(buyer, 'buyer-after-mint-vault')
    expect(before_lock['vaultNoRaw'] == '2000000' and int(before_lock['cooldownRemaining']) > 0, 'mint-and-vault records opposite inventory and an active cooldown')
    call('locked-vault-withdrawal', buyer, 'router', 'WithdrawFromVaultWithDeadline',
         [market, False, 2000000, ACCOUNT, deadline], expected_error='cooldown')
    after_lock = position(buyer, 'buyer-after-rejected-withdrawal')
    expect(all(before_lock[field] == after_lock[field] for field in ['walletYesRaw', 'walletNoRaw', 'vaultYesRaw', 'vaultNoRaw']),
           'on-chain cooldown rejection preserves both wallet and vault inventories')
    call('vault-deposit', buyer, 'router', 'DepositToVaultWithDeadline', [market, True, 1000000, ACCOUNT, deadline])
    p = position(buyer, 'buyer-after-vault-deposit')
    expect(p['vaultYesRaw'] == '1000000' and p['vaultNoRaw'] == '2000000', 'native deposit credits the selected vault side')
    expect(int(p['unlockAt']) >= int(before_lock['unlockAt']), 'additional deposit preserves or extends the existing unlock')
    call('fund-incentives', buyer, 'router', 'FundBudget', [market, 1000000], 1000000)
    call('close-market', buyer, 'pamm', 'CloseMarket', [market])
    call('settle-budget', buyer, 'router', 'SettleRebalanceBudget', [market])
    call('resolve-yes', buyer, 'pamm', 'Resolve', [market, True])
    call('finalize-market', buyer, 'router', 'FinalizeMarket', [market])
    before_claim = position(maker, 'maker-before-redemption')
    before = coins(maker, 'redemption-coins-before')
    _, tx = call('redeem-maker', maker, 'pamm', 'Claim', [market, maker['address']])
    verify_payout('redemption', maker, before, tx, 11000000)
    final = position(maker, 'maker-after-redemption')
    expect(before_claim['redeemableGrossRaw'] == '11000000' and final['walletYesRaw'] == '0', 'winning-share claim burns the maker winning balance')
    expect(final['walletNoRaw'] == '11000000', 'redemption leaves losing shares unchanged')

    market_info = rpc.view('FrontendMarketJSON', market_arg, 'market-final')
    for actor in [buyer, maker]:
        p = position(actor, actor['name'] + '-reloaded')
        for side, token in [('yes', market), ('no', market_info['noId'])]:
            expression = realm_path('shares')+'.BalanceOf(address(' + json.dumps(actor['address']) + '),' + json.dumps(token) + ').String()'
            cli = subprocess.run([key, 'query', 'vm/qeval_json', '-remote', args.rpc, '-data', expression],
                                 env=env, text=True, capture_output=True, check=True)
            (args.output / (actor['name'] + '-' + side + '-cli.log')).write_text(cli.stdout + cli.stderr)
            actual = text_view(rpc.query(expression, actor['name'] + '-' + side + '-balance'))
            expect(actual == cli_share_balance(cli.stdout) == p['walletYesRaw' if side == 'yes' else 'walletNoRaw'], actor['name'] + ' ' + side + ' agrees with independent share query')
    summary = {'schemaVersion': 1, 'protocolRevision': revision, 'gnoRevision': data['gnoRevision'], 'deployment': manifest,
               'binaryChecksums': data['binaries'], 'marketId': market, 'buyer': ACCOUNT, 'maker': maker['address'],
               'verified': True, 'checks': checks, 'transactions': transactions,
               'realWalletSigning': False, 'elapsedVaultCooldownVerified': False,
               'scope': 'Native CLI, two disposable accounts, real node time and execution'}
    (args.output / 'summary.json').write_text(json.dumps(summary, indent=2) + '\n')
    print(json.dumps({'verified': True, 'transactions': len(transactions), 'checks': len(checks), 'output': str(args.output)}), flush=True)


if __name__ == '__main__':
    main()
