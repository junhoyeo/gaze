#!/usr/bin/env python3
"""Seed a local AMM fixture, produce its manifest and optionally trade by CLI.

The public gnodev fixture key is deliberately disposable. The key home is kept
outside evidence; the script refuses non-loopback endpoints and other chains.
"""
import argparse
import base64
import hashlib
import json
import re
import subprocess
import time
from datetime import datetime
from pathlib import Path
from urllib.parse import urlparse
from common import ROOT, BUILD, environment, toolchain
from rpc import RPC, hash_hex, response_data, text_view

ACCOUNT = 'g1jg8mtutu9khhfwc4nxmuhcpftf0pajdhfvsqf5'
# This is gnodev's public fixture seed, never a private user wallet.
FIXTURE_SEED = 'source bonus chronic canvas draft south burst lottery vacant surface solve popular case indicate oppose farm nothing bullet exhibit title speed wink action roast'
FEE_RAW = '1000000'
GAS_WANTED = '1000000000'
MAX_DEPOSIT = '100000000'

def live_action_budgets():
    """Local policy ceilings, not estimates; the browser measures each request.

    Keep enough room for first-use storage (pooled book creation is substantially
    larger than an AMM trade). A successful single-call simulation tightens its
    requested storage cap before the exact second simulation and wallet review.
    """
    budgets = {}
    def add(names, gas, deposit):
        for name in names:
            budgets[name] = {'wanted': str(gas), 'feeRaw': str(gas // 1000), 'maxDepositRaw': str(deposit)}
    add(['router.BuyWithPolicy', 'router.SellWithSweep', 'router.MintAndVaultWithDeadline'], 500_000_000, 10_000_000)
    add(['router.DepositToVaultWithDeadline', 'pamm.Split'], 250_000_000, 5_000_000)
    add(['router.WithdrawFromVaultWithDeadline', 'router.ClaimProceeds', 'router.FinalizeMarket', 'pamm.Merge'], 250_000_000, 500_000)
    add(['router.SettleRebalanceBudget'], 500_000_000, 1_000_000)
    add(['router.FundBudget', 'pamm.Claim', 'pamm.ClaimAmount'], 125_000_000, 500_000)
    add(['orderbook.DepositShares', 'orderbook.CreateBidPool', 'orderbook.MigrateAskPosition', 'orderbook.MigrateBidPosition'], 250_000_000, 10_000_000)
    add(['orderbook.ClaimProceeds', 'orderbook.ClaimBidShares', 'orderbook.WithdrawFromPool',
         'orderbook.WithdrawFromBidPool', 'orderbook.ExitDepletedAskPool', 'orderbook.ExitDepletedBidPool'], 125_000_000, 500_000)
    return budgets

def history_url(value):
    url = urlparse(value)
    local = url.hostname in ('localhost', '127.0.0.1', '::1')
    if not url.hostname or url.username or url.password or url.query or url.fragment or (url.scheme != 'https' and not (local and url.scheme == 'http')):
        raise argparse.ArgumentTypeError('history URL must use HTTPS, or loopback HTTP, without credentials or query parameters')
    return value.rstrip('/')

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--rpc', default='http://127.0.0.1:26657')
    parser.add_argument('--round-trip', action='store_true')
    parser.add_argument('--output', type=Path, default=BUILD/'evidence')
    parser.add_argument('--history-url', type=history_url, help='optional read-only history service, e.g. http://127.0.0.1:8788')
    args = parser.parse_args()
    if urlparse(args.rpc).hostname not in ('127.0.0.1','localhost','::1'):
        raise ValueError('the public fixture key is restricted to a local node')
    # Validate the revision before contacting or mutating the node. The browser
    # requires a full commit hash; a dirty suffix cannot describe a deployment.
    revision = subprocess.check_output(['git','-C',str(ROOT),'rev-parse','HEAD'],text=True).strip()
    if not re.fullmatch(r'[0-9a-f]{40}', revision):
        raise ValueError('the protocol checkout must have a full Git commit hash')
    if subprocess.check_output(['git','-C',str(ROOT),'status','--porcelain','--untracked-files=normal'],text=True).strip():
        raise ValueError('commit protocol changes before seeding; deployment manifests require a clean checkout')
    data, env = toolchain(), environment()
    rpc = RPC(args.rpc, args.output)
    status = None
    for attempt in range(30):
        try:
            status = rpc.call('status', {}, 'status')
            if int(status['sync_info']['latest_block_height']) > 0:
                break
            status = None
            time.sleep(1)
        except (OSError, ValueError):
            time.sleep(1)
    if status is None or status['node_info']['network'] != 'gaze-local':
        raise ValueError('start the pinned local node on chain gaze-local first')
    abi = rpc.view('FrontendVersionJSON', '', 'abi')
    if abi.get('abi') != 'gauge-live-v1' or abi.get('schemaVersion') != 1:
        raise ValueError('node does not expose the expected live ABI')

    key_home = BUILD/'fixture-keys'
    key_binary = str(BUILD/'bin/gnokey')
    if not key_home.exists():
        key_home.mkdir(parents=True)
        subprocess.run([key_binary,'add','--recover','--insecure-password-stdin','-home',str(key_home),'gaze-fixture'],
                       input=FIXTURE_SEED+'\n\n\n', text=True, stdout=subprocess.DEVNULL, env=env, check=True)

    def native(name, function, arguments, send=0):
        command = [key_binary,'maketx','call','-pkgpath','gno.land/r/gauge/router','-func',function]
        for argument in arguments:
            command += ['-args', str(argument).lower() if isinstance(argument, bool) else str(argument)]
        if send:
            command += ['-send',str(send)+'ugnot']
        command += ['-home',str(key_home),'-remote',args.rpc,'-chainid','gaze-local','-gas-fee',FEE_RAW+'ugnot',
                    '-gas-wanted',GAS_WANTED,'-max-deposit',MAX_DEPOSIT+'ugnot','-broadcast','-insecure-password-stdin','gaze-fixture']
        run = subprocess.run(command, input='\n', text=True, capture_output=True, env=env, timeout=180)
        log = run.stdout+run.stderr
        (args.output/(name+'.log')).write_text(log)
        if run.returncode or not re.search(r'^OK!$', log, re.M):
            raise RuntimeError(name+' failed; inspect '+str(args.output/(name+'.log')))
        tx_hash = hash_hex(re.search(r'^TX HASH:\s+(\S+)', log, re.M).group(1))
        result = rpc.transaction(tx_hash, name+'-tx')
        if result['tx_result']['ResponseBase']['Error'] is not None:
            raise ValueError('included transaction failed')
        print(name, tx_hash, 'height', result['height'])
        return log, tx_hash

    now = int(datetime.fromisoformat(status['sync_info']['latest_block_time'].replace('Z','+00:00')).timestamp())
    description = 'Gaze Live AMM reference'
    log, bootstrap = native('bootstrap','BootstrapMarket',[description,ACCOUNT,now+7*86400,False,'30',1000000000,ACCOUNT],1000000000)
    market = re.findall(r'^\("([a-f0-9]{64})" string\)$', log, re.M)[0]
    (args.output/'market-id.txt').write_text(market+'\n')
    account_arg = 'address('+json.dumps(ACCOUNT)+')'
    market_arg = json.dumps(market)

    def position(name):
        return rpc.view('FrontendPositionJSON', market_arg+','+account_arg, name)

    def coins(name):
        rpc.call('abci_query', {'path':'bank/balances/'+ACCOUNT,'data':'','height':'0','prove':False}, name)

    if args.round_trip:
        before = position('position-before-buy')
        coins('coins-before-buy')
        deadline = int(time.time())+600
        quote = rpc.view('QuoteBuyWithPolicyJSON', ','.join([market_arg,'true','10000000','9999',account_arg,account_arg,'false',str(deadline)]), 'buy-quote')
        _, buy = native('buy','BuyWithPolicy',[market,True,10000000,int(quote['desiredSharesRaw'])*99//100,9999,ACCOUNT,False,deadline],10000000)
        after_buy = position('position-after-buy')
        coins('coins-after-buy')
        sale_size = int(after_buy['walletYesRaw'])//2
        sale_quote = rpc.view('QuoteSellWithPolicyJSON', ','.join([market_arg,'true',str(sale_size),'0',account_arg,account_arg,str(deadline)]), 'sell-quote')
        _, sell = native('sell','SellWithSweep',[market,True,sale_size,int(sale_quote['collateralOutRaw'])*99//100,0,ACCOUNT,deadline])
        after_sell = position('position-after-sell')
        coins('coins-after-sell')
        reloaded = position('position-reloaded')
        market_info = rpc.view('FrontendMarketJSON', market_arg, 'market')
        for side, token in [('yes',market),('no',market_info['noId'])]:
            expression = 'gno.land/r/gauge/shares.BalanceOf('+account_arg+','+json.dumps(token)+').String()'
            cli = subprocess.run([key_binary,'query','vm/qeval_json','-remote',args.rpc,'-data',expression], capture_output=True, text=True, env=env, check=True)
            (args.output/('cli-'+side+'-balance.log')).write_text(cli.stdout+cli.stderr)
            exact = text_view(rpc.query(expression,'independent-'+side+'-balance'))
            if exact != reloaded['walletYesRaw' if side=='yes' else 'walletNoRaw']:
                raise ValueError('independent outcome balance differs from portfolio view')
        summary = {'marketId':market,'account':ACCOUNT,'buyHash':buy,'sellHash':sell,'feeRaw':FEE_RAW,
                   'before':before,'afterBuy':after_buy,'afterSell':after_sell,'reloaded':reloaded,'buyQuote':quote,'sellQuote':sale_quote}
        (args.output/'summary.json').write_text(json.dumps(summary,indent=2)+'\n')

    # Bind the manifest to actual served source, including lazy-loaded realms.
    digest = hashlib.sha256()
    for file in sorted(list((ROOT/'p/gauge').rglob('*.gno'))+list((ROOT/'r/gauge').rglob('*.gno'))):
        if file.name.endswith(('_test.gno','_filetest.gno')):
            continue
        relative = file.relative_to(ROOT).as_posix()
        query = rpc.call('abci_query', {'path':'vm/qfile','data':base64.b64encode(('gno.land/'+relative).encode()).decode(),'height':'0','prove':False}, 'source-'+relative.replace('/','_'))
        served = response_data(query)
        if served != file.read_bytes():
            raise ValueError('node source differs from checkout: '+relative)
        digest.update(relative.encode()+b'\0'+hashlib.sha256(served).digest())
    status = rpc.call('status', {}, 'manifest-status')
    height = status['sync_info']['latest_block_height']
    block = rpc.call('block', {'height':height}, 'manifest-anchor')
    anchor = {'height':height,'blockHash':hash_hex(block['block_meta']['block_id']['hash'])}
    fingerprint = hashlib.sha256(('gaze-local|'+anchor['blockHash']+'|'+digest.hexdigest()).encode()).hexdigest()
    manifest = {'schemaVersion':1,'deploymentId':'gaze-local-'+fingerprint[:24],'chainId':'gaze-local','rpcUrl':args.rpc,
                'protocolRevision':revision,'gnoRevision':data['gnoRevision'],'sourceDigest':digest.hexdigest(),
                'realms':{name:'gno.land/r/gauge/'+name for name in ('router','pamm','shares','orderbook')},
                'coinDenom':'ugnot','shareDecimals':6,'gas':{'feeRaw':FEE_RAW,'wanted':GAS_WANTED,'maxDepositRaw':MAX_DEPOSIT,'actions':live_action_budgets()},
                'capabilities':{'qevalJson':True,'simulation':True},'anchor':anchor,'fixtureMarkets':[market]}
    if args.history_url:
        manifest['historyUrl'] = args.history_url
    (BUILD/'deployment.json').write_text(json.dumps(manifest,indent=2)+'\n')
    print('Market:',market)
    print('Manifest:',BUILD/'deployment.json')

if __name__ == '__main__':
    main()
