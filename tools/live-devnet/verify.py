#!/usr/bin/env python3
"""Independently verify a captured native buy -> partial sale -> reload bundle.

Use --rpc to fetch both exact hashes again and reread the final position. The
verifier never broadcasts, signs, or infers an executed route from its quote.
"""
import argparse
import base64
import hashlib
import json
import re
from pathlib import Path
from rpc import RPC, hash_hex, response_data, text_view

if not __debug__:
    raise RuntimeError('Run the verifier without Python optimization so all checks execute.')

def raw(value):
    if not isinstance(value, str) or not re.fullmatch(r'0|[1-9][0-9]*', value):
        raise ValueError('raw amounts must be canonical nonnegative decimal strings')
    return int(value)

def coins(value):
    if value == '':
        return 0
    match = re.fullmatch(r'(-?[0-9]+)ugnot', value)
    if match is None:
        raise ValueError('fixture evidence must contain only ugnot')
    return int(match.group(1))

def receipt(transaction, expected_hash):
    if hash_hex(transaction['hash']) != expected_hash:
        raise ValueError('transaction lookup returned a different hash')
    if hashlib.sha256(base64.b64decode(transaction['tx'], validate=True)).hexdigest().upper() != expected_hash:
        raise ValueError('returned transaction bytes do not match the hash')
    result = transaction['tx_result']['ResponseBase']
    if result['Error'] is not None:
        raise ValueError('transaction was included but execution failed')
    matches = [event for event in result['Events'] if event.get('type') == 'TradeReceipt'
               and event.get('pkg_path') == 'gno.land/r/gauge/router']
    if len(matches) != 1:
        raise ValueError('expected exactly one receipt emitted by the trusted router')
    attributes = [attribute['value'] for attribute in matches[0]['attrs'] if attribute['key'] == 'receipt']
    if len(attributes) != 1:
        raise ValueError('ambiguous receipt attribute')
    value = json.loads(attributes[0])
    assert value['schemaVersion'] == 1 and value['kind'] == 'receipt'
    assert value['observedHeight'] == transaction['height']
    return value

def verify(directory, remote=None):
    directory = Path(directory)
    def load(name):
        return json.loads((directory/(name+'.json')).read_text())
    summary = load('summary')
    market, account = summary['marketId'], summary['account']
    if not re.fullmatch(r'[a-f0-9]{64}', market) or not re.fullmatch(r'g1[a-z0-9]{38}', account):
        raise ValueError('unexpected fixture identity')
    buy_tx, sell_tx = load('buy-tx')['result'], load('sell-tx')['result']
    if remote:
        rpc = RPC(remote, directory/'verification')
        buy_tx = rpc.transaction(summary['buyHash'], 'buy-tx')
        sell_tx = rpc.transaction(summary['sellHash'], 'sell-tx')
        actual = rpc.view('FrontendPositionJSON', json.dumps(market)+',address('+json.dumps(account)+')', 'reloaded')
        for field in ('walletYesRaw','walletNoRaw','vaultYesRaw','vaultNoRaw','claimableRaw'):
            assert actual[field] == summary['reloaded'][field], 'current position differs from captured final position'
    buy, sell = receipt(buy_tx, summary['buyHash']), receipt(sell_tx, summary['sellHash'])
    for record in (buy, sell):
        assert record['marketId'] == market and record['account'] == account and record['recipient'] == account
    assert buy['action'] == 'buy' and not buy['allowVaultMint'] and buy['buyYes']
    assert sell['action'] == 'sell' and sell['buyYes']
    assert raw(buy['oppositeVaultSharesRaw']) == 0
    assert len({route['venue'] for route in buy['routes']}) == 4
    assert sum(raw(route['collateralRaw']) for route in buy['routes'])+raw(buy['refundRaw']) == raw(buy['inputRaw'])
    assert sum(raw(route['sharesRaw']) for route in buy['routes']) == raw(buy['desiredSharesRaw'])
    assert sum(raw(route['collateralRaw']) for route in sell['routes']) == raw(sell['collateralOutRaw'])
    assert sum(raw(route['sharesRaw']) for route in sell['routes'])+raw(sell['returnedYesRaw']) == raw(sell['inputRaw'])
    assert raw(buy['desiredSharesRaw']) >= raw(buy['minimumOutputRaw'])
    assert raw(sell['collateralOutRaw']) >= raw(sell['minimumOutputRaw'])
    before, after_buy, after_sell, reloaded = [summary[name] for name in ('before','afterBuy','afterSell','reloaded')]
    assert raw(after_buy['walletYesRaw']) == raw(before['walletYesRaw'])+raw(buy['desiredSharesRaw'])
    assert raw(after_buy['walletNoRaw']) == raw(before['walletNoRaw'])
    assert raw(after_sell['walletYesRaw']) == raw(after_buy['walletYesRaw'])-raw(sell['inputRaw'])+raw(sell['returnedYesRaw'])
    assert raw(after_sell['walletNoRaw']) == raw(after_buy['walletNoRaw'])+raw(sell['returnedNoRaw'])
    for field in ('walletYesRaw','walletNoRaw','vaultYesRaw','vaultNoRaw','claimableRaw'):
        assert after_sell[field] == reloaded[field]
    for side in ('yes','no'):
        independent = text_view(load('independent-'+side+'-balance')['result'])
        assert independent == reloaded['walletYesRaw' if side == 'yes' else 'walletNoRaw']

    fee = raw(summary['feeRaw'])
    charges = []
    for transaction in (buy_tx, sell_tx):
        storage = sum(coins(event['fee_delta']) for event in transaction['tx_result']['ResponseBase']['Events']
                      if event.get('@type') == '/tm.StorageDepositEvent')
        charges.append(fee+storage)
    bank = [coins(json.loads(response_data(load(name)['result']))) for name in ('coins-before-buy','coins-after-buy','coins-after-sell')]
    assert bank[1] == bank[0]-raw(buy['inputRaw'])+raw(buy['refundRaw'])-charges[0]
    assert bank[2] == bank[1]+raw(sell['collateralOutRaw'])-charges[1]
    return {'verified':True,'buyHash':summary['buyHash'],'sellHash':summary['sellHash'],
            'buyHeight':buy_tx['height'],'sellHeight':sell_tx['height'],
            'remainingYesRaw':reloaded['walletYesRaw'],'remainingNoRaw':reloaded['walletNoRaw'],
            'returnedYesRaw':sell['returnedYesRaw'],'returnedNoRaw':sell['returnedNoRaw'],
            'buyChainChargesRaw':str(charges[0]),'sellChainChargesRaw':str(charges[1])}

if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('directory', type=Path)
    parser.add_argument('--rpc')
    args = parser.parse_args()
    print(json.dumps(verify(args.directory, args.rpc), indent=2))
