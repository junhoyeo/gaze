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
from common import realm_path
from rpc import RPC, hash_hex, response_data, text_view

if not __debug__:
    raise RuntimeError('Run the verifier without Python optimization so all checks execute.')

MAX_TX_BYTES = 1_048_576
MAX_INT64 = (1 << 63) - 1

def raw(value):
    if not isinstance(value, str) or not re.fullmatch(r'0|[1-9][0-9]*', value):
        raise ValueError('raw amounts must be canonical nonnegative decimal strings')
    return int(value)

def coins(value):
    if value == '':
        return 0
    return _ugnot(value)

def transaction_bytes(transaction, expected_hash):
    if hash_hex(transaction['hash']) != expected_hash:
        raise ValueError('transaction lookup returned a different hash')
    encoded = transaction['tx']
    if not isinstance(encoded, str) or len(encoded) > 4*((MAX_TX_BYTES+2)//3):
        raise ValueError('native transaction exceeds the verifier size bound')
    data = base64.b64decode(encoded, validate=True)
    if not data or len(data) > MAX_TX_BYTES:
        raise ValueError('invalid native transaction size')
    if hashlib.sha256(data).hexdigest().upper() != expected_hash:
        raise ValueError('returned transaction bytes do not match the hash')
    return data

def _varint(data, offset):
    value = 0
    for index in range(10):
        if offset >= len(data):
            raise ValueError('truncated transaction varint')
        byte = data[offset]
        offset += 1
        if index == 9 and byte > 1:
            raise ValueError('transaction varint exceeds uint64')
        value |= (byte & 127) << (7*index)
        if not byte & 128:
            if index and byte == 0:
                raise ValueError('noncanonical transaction varint')
            return value, offset
    raise ValueError('transaction varint exceeds uint64')

def _fields(data):
    offset = 0
    while offset < len(data):
        tag, offset = _varint(data, offset)
        field, wire = tag >> 3, tag & 7
        if not 0 < field < (1 << 29):
            raise ValueError('invalid transaction field number')
        if wire == 0:
            value, offset = _varint(data, offset)
        elif wire in (1, 2, 5):
            if wire == 2:
                size, offset = _varint(data, offset)
            else:
                size = 8 if wire == 1 else 4
            if size > len(data)-offset:
                raise ValueError('truncated transaction field')
            value = data[offset:offset+size]
            offset += size
        else:
            raise ValueError('unsupported transaction wire type')
        yield field, wire, value

def _ugnot(value):
    if not isinstance(value, str) or not re.fullmatch(r'(0|[1-9][0-9]*)ugnot', value):
        raise ValueError('expected a canonical nonnegative ugnot amount')
    amount = int(value[:-5])
    if amount > MAX_INT64:
        raise ValueError('ugnot amount exceeds the native coin range')
    return amount

def included_fee(transaction, expected_hash):
    """Read std.Tx.Fee from hash-bound Amino bytes, independently of the UI.

    The native transaction has no outer type or length prefix. See the pinned
    tm2/pkg/std/std.proto: Tx.fee is field 2; Fee contains sint64 gas_wanted
    (field 1, zigzag varint) and the gas_fee coin string (field 2).
    """
    data = transaction_bytes(transaction, expected_hash)
    fees = []
    for field, wire, value in _fields(data):
        if field in (1, 2, 3, 4) and wire != 2:
            raise ValueError('invalid std.Tx field encoding')
        if field == 2:
            fees.append(value)
    if len(fees) != 1:
        raise ValueError('expected exactly one included transaction fee')
    values = {}
    for field, wire, value in _fields(fees[0]):
        if field not in (1, 2):
            continue
        if field in values or wire != (0 if field == 1 else 2):
            raise ValueError('ambiguous or malformed included transaction fee')
        values[field] = value
    wanted = values.get(1, 0)
    wanted = (wanted >> 1) ^ -(wanted & 1)
    if not 0 <= wanted <= MAX_INT64 or 2 not in values:
        raise ValueError('invalid included transaction gas budget')
    fee = _ugnot(values[2].decode('utf-8'))
    return {'gasFeeRaw': str(fee), 'gasWantedRaw': str(wanted), 'denom': 'ugnot'}

def storage_accounting(events):
    """Mirror native storage accounting, keeping refunds separate from payouts."""
    deposits, refunds = 0, 0
    for event in events:
        if event.get('@type') == '/tm.StorageDepositEvent':
            deposits += _ugnot(event['fee_delta'])
        elif event.get('@type') == '/tm.StorageUnlockEvent':
            refund = _ugnot(event['fee_refund'])
            # Amino may omit a false scalar; missing means its zero value.
            withheld = event.get('refund_withheld', False)
            if not isinstance(withheld, bool):
                raise ValueError('invalid storage refund withholding flag')
            if not withheld:
                refunds += refund
    return {'storageDepositsRaw': str(deposits), 'storageRefundsRaw': str(refunds)}

def receipt(transaction, expected_hash):
    transaction_bytes(transaction, expected_hash)
    result = transaction['tx_result']['ResponseBase']
    if result['Error'] is not None:
        raise ValueError('transaction was included but execution failed')
    matches = [event for event in result['Events'] if event.get('type') == 'TradeReceipt'
               and event.get('pkg_path') == realm_path('router')]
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

    charges = []
    fee_details = []
    for transaction, tx_hash in ((buy_tx, summary['buyHash']), (sell_tx, summary['sellHash'])):
        fee = included_fee(transaction, tx_hash)
        assert int(transaction['tx_result']['GasWanted']) == raw(fee['gasWantedRaw']), 'included gas budget differs from execution result'
        storage = storage_accounting(transaction['tx_result']['ResponseBase']['Events'])
        charges.append(raw(fee['gasFeeRaw'])+raw(storage['storageDepositsRaw'])-raw(storage['storageRefundsRaw']))
        fee_details.append(dict(fee, **storage))
    bank = [coins(json.loads(response_data(load(name)['result']))) for name in ('coins-before-buy','coins-after-buy','coins-after-sell')]
    assert bank[1] == bank[0]-raw(buy['inputRaw'])+raw(buy['refundRaw'])-charges[0]
    assert bank[2] == bank[1]+raw(sell['collateralOutRaw'])-charges[1]
    return {'verified':True,'buyHash':summary['buyHash'],'sellHash':summary['sellHash'],
            'buyHeight':buy_tx['height'],'sellHeight':sell_tx['height'],
            'remainingYesRaw':reloaded['walletYesRaw'],'remainingNoRaw':reloaded['walletNoRaw'],
            'returnedYesRaw':sell['returnedYesRaw'],'returnedNoRaw':sell['returnedNoRaw'],
            'buyChainChargesRaw':str(charges[0]),'sellChainChargesRaw':str(charges[1]),
            'buyFee':fee_details[0],'sellFee':fee_details[1]}

if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('directory', type=Path)
    parser.add_argument('--rpc')
    args = parser.parse_args()
    print(json.dumps(verify(args.directory, args.rpc), indent=2))
