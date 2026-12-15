#!/usr/bin/env python3
"""Resume real elapsed-time vault acceptance on the pinned local deployment.

Run seed.py first. The default invocation advances every currently eligible
stage, writes a checkpoint, and exits 3 while time is still required. --watch
keeps polling in intervals of at most 60 seconds. Neither mode changes node
time, skips heights, imports a mature state, or treats a pending run as a pass.

The normal fixture needs 1,800 seconds of sustained pool depth and the actual
six-hour deposit cooldown. --cooldown late covers the actual 24-hour lock for
a deposit within twelve hours of close. Both chain time and wall time must
elapse. All keys used here are the public, disposable gnodev fixtures.
"""
import argparse
import fcntl
import json
import re
import subprocess
import time
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import urlparse

from common import BUILD, ROOT, environment, toolchain, realm_path, source_digest
from rpc import RPC, hash_hex, response_data
from seed import ACCOUNT, FIXTURE_SEED, FEE_RAW, GAS_WANTED, MAX_DEPOSIT
from verify import included_fee, storage_accounting


WINDOW_SECONDS = 1800
LOCK_SECONDS = {'normal': 21600, 'late': 86400}
POOL_RAW = 1_000_000_000
VAULT_RAW = 10_000_000
TRADE_RAW = 1_000_000
INCENTIVE_RAW = 1_000_003
# The isolated 50/50 pool offers both sides at 5,000 bps + half the 100 bps spread.
SHARES_PER_TRADE = TRADE_RAW * 10_000 // 5_050


def utc_now():
    return datetime.now(timezone.utc).isoformat()


def block_time(block):
    raw = block['block']['header']['time']
    return int(datetime.fromisoformat(raw.replace('Z', '+00:00')).timestamp())


def exact_raw(value):
    if not isinstance(value, str) or not re.fullmatch(r'0|[1-9][0-9]*', value):
        raise ValueError('expected a canonical nonnegative raw amount')
    return int(value)


def verify_accounting(view):
    if view.get('schemaVersion') != 1 or view.get('accountingComplete') is not True:
        raise AssertionError('the fresh fixture must have complete attributed accounting')
    if exact_raw(view['claimableRaw']) != exact_raw(view['saleProceedsRaw']) + exact_raw(view['rewardsRaw']):
        raise AssertionError('sale proceeds plus funded rewards differ from the combined claim')
    if 'yes' in view:
        for side in ('yes', 'no'):
            row = view[side]
            if row.get('accountingComplete') is not True or exact_raw(row['claimableRaw']) != exact_raw(row['saleProceedsRaw']) + exact_raw(row['rewardsRaw']):
                raise AssertionError('a side does not reconcile its exact receivables')
        for field in ('claimableRaw', 'saleProceedsRaw', 'rewardsRaw'):
            if exact_raw(view[field]) != exact_raw(view['yes'][field]) + exact_raw(view['no'][field]):
                raise AssertionError('the side totals do not reconcile with the combined position')


def trusted_events(transaction, realm, kind):
    events = transaction['tx_result']['ResponseBase']['Events'] or []
    found = []
    for event in events:
        if event.get('pkg_path') == realm and event.get('type') == kind:
            fields = {item['key']: item['value'] for item in event['attrs']}
            if len(fields) != len(event['attrs']):
                raise ValueError('event contains duplicate attribute keys')
            found.append(fields)
    return found


def verify_claim_event(transaction, market, owner, recipient, accounting):
    events = trusted_events(transaction, realm_path('router'), 'ProceedsClaimed')
    if len(events) != 1:
        raise AssertionError('expected one claim event from the deployed router')
    event = events[0]
    expected = {
        'schemaVersion': '1', 'marketId': market, 'user': owner, 'recipient': recipient,
        'accountingComplete': 'true', 'amount': accounting['claimableRaw'],
        'saleProceedsRaw': accounting['saleProceedsRaw'], 'rewardsRaw': accounting['rewardsRaw'],
        'yesSaleProceedsRaw': accounting['yes']['saleProceedsRaw'],
        'noSaleProceedsRaw': accounting['no']['saleProceedsRaw'],
        'yesRewardsRaw': accounting['yes']['rewardsRaw'], 'noRewardsRaw': accounting['no']['rewardsRaw'],
    }
    if any(event.get(key) != value for key, value in expected.items()):
        raise AssertionError('actual claim categories or recipient differ from the pre-claim state')


def pending_seconds(chain_now, wall_now, chain_target, wall_target):
    return max(0, chain_target - chain_now, int(wall_target - wall_now + 0.999999))


class Acceptance:
    def __init__(self, args):
        self.args = args
        endpoint = urlparse(args.rpc)
        if endpoint.scheme != 'http' or endpoint.hostname not in ('127.0.0.1', 'localhost', '::1') or endpoint.username or endpoint.password:
            raise ValueError('public fixture keys may only sign against a loopback HTTP node')
        self.output = args.output.resolve()
        self.output.mkdir(parents=True, exist_ok=True)
        self.checkpoint = self.output / 'checkpoint.json'
        self.checkpoint_lock = (self.output / 'checkpoint.lock').open('a')
        try:
            fcntl.flock(self.checkpoint_lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise RuntimeError('another runner is already using this checkpoint; no action was submitted') from error
        self.manifest = json.loads(args.manifest.read_text())
        self.env, self.toolchain = environment(), toolchain()
        self.key = str(BUILD / 'bin/gnokey')
        self.rpc = RPC(args.rpc, self.output / 'rpc')
        self.buyer = {'address': ACCOUNT, 'name': 'gaze-fixture', 'home': str(BUILD / 'fixture-keys')}
        self.state = json.loads(self.checkpoint.read_text()) if self.checkpoint.exists() else None
        self.validate_deployment()
        if self.state is None:
            self.state = {
                'schemaVersion': 1, 'scenario': 'real-time-qualified-vault', 'complete': False,
                'phase': 'initialize', 'cooldownPolicy': args.cooldown, 'createdAt': utc_now(),
                'scenarioId': str(time.time_ns()), 'deploymentId': self.manifest['deploymentId'],
                'sourceDigest': self.manifest['sourceDigest'], 'protocolRevision': self.manifest['protocolRevision'],
                'gnoRevision': self.toolchain['gnoRevision'], 'anchor': self.manifest['anchor'],
                'rpcUrl': args.rpc, 'actions': {}, 'observations': {}, 'checks': [],
            }
            self.save()
        elif any(self.state.get(key) != value for key, value in {
            'deploymentId': self.manifest['deploymentId'], 'sourceDigest': self.manifest['sourceDigest'],
            'protocolRevision': self.manifest['protocolRevision'], 'gnoRevision': self.toolchain['gnoRevision'],
            'cooldownPolicy': args.cooldown, 'rpcUrl': args.rpc,
        }.items()):
            raise ValueError('the checkpoint belongs to a different source, deployment, endpoint, or cooldown policy')
        self.maker = self.prepare_maker()
        if self.state.get('maker') not in (None, self.maker['address']):
            raise ValueError('the resumed maker key differs from the checkpoint')
        self.state['maker'] = self.maker['address']
        self.save()

    def save(self):
        self.state['updatedAt'] = utc_now()
        target = self.checkpoint.with_suffix('.tmp')
        target.write_text(json.dumps(self.state, indent=2) + '\n')
        target.replace(self.checkpoint)

    def validate_deployment(self):
        if self.manifest.get('chainId') != 'gaze-local' or self.manifest.get('rpcUrl', '').rstrip('/') != self.args.rpc.rstrip('/'):
            raise ValueError('seed a manifest for this exact local endpoint first')
        if self.manifest.get('gnoRevision') != self.toolchain['gnoRevision'] or source_digest(ROOT) != self.manifest.get('sourceDigest'):
            raise ValueError('the checkout or pinned runtime differs from the seeded deployment')
        status = self.rpc.call('status', {}, 'validation-status')
        if status['node_info']['network'] != 'gaze-local':
            raise ValueError('the fixture is restricted to chain gaze-local')
        anchor = self.rpc.call('block', {'height': str(self.manifest['anchor']['height'])}, 'validation-anchor')
        if hash_hex(anchor['block_meta']['block_id']['hash']) != self.manifest['anchor']['blockHash']:
            raise ValueError('the local node was reset after seeding')
        if self.rpc.view('FrontendVersionJSON', '', 'validation-abi').get('abi') != 'gauge-live-v1':
            raise ValueError('unexpected frontend ABI')

    def prepare_maker(self):
        home = BUILD / 'mature-vault-maker-keys'
        if not home.exists():
            home.mkdir(parents=True)
            subprocess.run([self.key, 'add', '-recover', '-account', '2', '-nobackup', '-home', str(home),
                            '-insecure-password-stdin', 'gaze-mature-maker'], input=FIXTURE_SEED + '\n\n\n',
                           text=True, capture_output=True, check=True, env=self.env)
        listing = subprocess.check_output([self.key, 'list', '-home', str(home)], text=True, env=self.env)
        addresses = set(re.findall(r'\bg1[02-9ac-hj-np-z]{38}\b', listing))
        if len(addresses) != 1 or ACCOUNT in addresses:
            raise ValueError('expected the distinct disposable HD account 2')
        return {'address': addresses.pop(), 'name': 'gaze-mature-maker', 'home': str(home)}

    def head(self, name):
        status = self.rpc.call('status', {}, name + '-status')
        block = self.rpc.call('block', {'height': str(status['sync_info']['latest_block_height'])}, name + '-block')
        return {'height': str(block['block']['header']['height']), 'time': block_time(block),
                'blockHash': hash_hex(block['block_meta']['block_id']['hash'])}

    def expect(self, condition, description):
        if not condition:
            raise AssertionError(description)
        if description not in self.state['checks']:
            self.state['checks'].append(description)
        self.save()

    def native(self, name, actor, realm, function, arguments, send=0, expected_error=None):
        native = ['call', '-pkgpath', realm_path(realm), '-func', function,
                  '-max-deposit', MAX_DEPOSIT + 'ugnot']
        for arg in arguments:
            native += ['-args', str(arg).lower() if isinstance(arg, bool) else str(arg)]
        if send:
            native += ['-send', str(send) + 'ugnot']
        return self.sign(name, actor, native, expected_error)

    def sign(self, name, actor, arguments, expected_error=None):
        # Persist the action before invoking the signer. An interruption with
        # no hash is an unknown submission, never permission to resubmit.
        action = self.state['actions'].get(name)
        log_path = self.output / (name + '.log')
        if action is None:
            action = {'caller': actor['address'], 'arguments': arguments, 'expectedError': expected_error,
                      'status': 'submitting', 'startedAt': utc_now(), 'feeRaw': FEE_RAW,
                      'gasWanted': GAS_WANTED, 'maxDepositRaw': MAX_DEPOSIT}
            self.state['actions'][name] = action
            self.save()
            command = [self.key, 'maketx'] + arguments + [
                '-home', actor['home'], '-remote', self.args.rpc, '-chainid', 'gaze-local',
                '-gas-fee', FEE_RAW + 'ugnot', '-gas-wanted', GAS_WANTED,
                '-broadcast', '-simulate', 'skip', '-insecure-password-stdin', actor['name'],
            ]
            with log_path.open('w') as log:
                process = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=log, stderr=subprocess.STDOUT,
                                           text=True, env=self.env)
                try:
                    process.communicate('\n', timeout=180)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.communicate()
                action['commandExitCode'] = process.returncode
            action['status'] = 'unknown'
            self.save()
        elif action['caller'] != actor['address'] or action.get('expectedError') != expected_error or action['arguments'] != arguments:
            raise ValueError('checkpoint action identity changed')
        if not action.get('hash'):
            match = re.search(r'^TX HASH:\s+(\S+)', log_path.read_text() if log_path.exists() else '', re.M)
            if not match:
                raise RuntimeError(name + ' has unknown submission status; inspect its log and chain before any manual recovery. No automatic retry was made.')
            action['hash'] = hash_hex(match.group(1))
            action['status'] = 'submitted'
            self.save()
        transaction = self.rpc.transaction(action['hash'], name + '-tx')
        execution = transaction['tx_result']['ResponseBase']
        action['includedFee'] = included_fee(transaction, action['hash'])
        action['storageAccounting'] = storage_accounting(execution['Events'] or [])
        if action['includedFee']['gasFeeRaw'] != action['feeRaw'] or action['includedFee']['gasWantedRaw'] != action['gasWanted']:
            raise ValueError('the included transaction fee differs from the recorded signed budget')
        failed = execution['Error'] is not None
        if expected_error:
            self.expect(failed and expected_error.lower() in (execution.get('Log') or '').lower(),
                        name + ' is rejected by the on-chain ' + expected_error + ' rule')
        elif failed:
            action['status'] = 'failed'
            self.save()
            raise RuntimeError(name + ' was included but failed; inspect its execution result')
        action['status'], action['height'] = 'confirmed', str(transaction['height'])
        action['executionSucceeded'] = not failed
        self.save()
        print(name, action['hash'], 'height', action['height'], flush=True)
        return transaction

    def market_args(self, actor):
        return json.dumps(self.state['marketId']) + ',address(' + json.dumps(actor['address']) + ')'

    def position(self, actor, name):
        result = self.rpc.view('FrontendPositionJSON', self.market_args(actor), name)
        verify_accounting(result)
        return result

    def accounting(self, actor, name):
        result = self.rpc.view('FrontendVaultAccountingJSON', self.market_args(actor), name)
        verify_accounting(result)
        return result

    def coins(self, actor, name):
        result = self.rpc.call('abci_query', {'path': 'bank/balances/' + actor['address'], 'data': '',
                              'height': '0', 'prove': False}, name)
        value = json.loads(response_data(result))
        if not isinstance(value, str) or not re.fullmatch(r'(0|[1-9][0-9]*)ugnot', value):
            raise ValueError('unexpected native bank balance')
        return int(value[:-5])

    def remember(self, name, read):
        if name not in self.state['observations']:
            self.state['observations'][name] = read()
            self.save()
        return self.state['observations'][name]

    def initialize(self):
        head = self.remember('initialHead', lambda: self.head('initial'))
        self.sign('fund-maker', self.buyer, ['send', '-to', self.maker['address'], '-send', '2000000000ugnot'])
        duration = 7 * 86400 if self.args.cooldown == 'normal' else 11 * 3600
        tx = self.native('bootstrap', self.buyer, 'router', 'BootstrapMarket',
                         ['Gaze timed vault ' + self.state['scenarioId'], ACCOUNT, head['time'] + duration,
                          True, '30', POOL_RAW, ACCOUNT], POOL_RAW)
        created = trusted_events(tx, realm_path('pamm'), 'Created')
        self.expect(len(created) == 1, 'bootstrap records one market from the trusted PAMM realm')
        self.state['marketId'] = created[0]['marketId']
        bootstrap_block = self.rpc.call('block', {'height': str(tx['height'])}, 'bootstrap-block')
        self.state.setdefault('windowStartedAt', block_time(bootstrap_block))
        self.state.setdefault('windowWallStartedAt', time.time())
        self.save()
        market = self.state['marketId']
        self.native('split-maker', self.maker, 'pamm', 'Split', [market, 2 * VAULT_RAW, self.maker['address']], 2 * VAULT_RAW)
        for side, is_yes in [('yes', True), ('no', False)]:
            deposit = self.native('deposit-' + side, self.maker, 'router', 'DepositToVaultWithDeadline',
                                  [market, is_yes, VAULT_RAW, self.maker['address'], 0])
        deposit_block = self.rpc.call('block', {'height': str(deposit['height'])}, 'last-deposit-block')
        initial = self.remember('initialPosition', lambda: self.position(self.maker, 'initial-position'))
        self.expect(initial['vaultYesRaw'] == initial['vaultNoRaw'] == str(VAULT_RAW), 'both maker vault sides start with the exact fixture inventory')
        self.state['unlockAt'] = int(initial['unlockAt'])
        self.state.setdefault('depositWallStartedAt', time.time())
        self.expect(self.state['unlockAt'] - block_time(deposit_block) == LOCK_SECONDS[self.args.cooldown],
                    'the actual deposit unlock matches the selected six-hour or twenty-four-hour policy')
        self.expect(0 < int(initial['cooldownRemaining']) <= LOCK_SECONDS[self.args.cooldown], 'the initial deposit has its on-chain withdrawal cooldown')
        self.native('fund-budget', self.buyer, 'router', 'FundBudget', [market, INCENTIVE_RAW], INCENTIVE_RAW)
        self.native('locked-withdraw', self.maker, 'router', 'WithdrawFromVaultWithDeadline',
                    [market, True, VAULT_RAW, self.maker['address'], 0], expected_error='cooldown')
        self.native('locked-claim', self.maker, 'router', 'ClaimProceeds',
                    [market, self.maker['address']], expected_error='cooldown')
        after = self.position(self.maker, 'after-lock-rejections')
        self.expect(all(initial[key] == after[key] for key in ('walletYesRaw', 'walletNoRaw', 'vaultYesRaw', 'vaultNoRaw')),
                    'rejected early withdrawal and claim leave both outcome inventories unchanged')
        self.state['phase'] = 'history-window'
        self.save()

    def wait_for(self, reason, chain_target, wall_target):
        head = self.head('wait-' + reason)
        remaining = pending_seconds(head['time'], time.time(), chain_target, wall_target)
        self.state['wait'] = {'reason': reason, 'observedBlock': head, 'requiredBlockTime': chain_target,
                              'requiredWallTime': wall_target, 'remainingSeconds': remaining}
        self.save()
        if remaining:
            print('PENDING:', reason, 'requires', remaining, 'more real seconds; checkpoint', self.checkpoint, flush=True)
            return False
        return True

    def qualified_trades(self):
        market = self.state['marketId']
        for side, is_yes in [('yes', True), ('no', False)]:
            name = 'vault-buy-' + side
            before = self.remember(name + '-before', lambda: self.position(self.maker, name + '-before'))
            if name not in self.state['actions']:
                head = self.head(name)
                deadline = head['time'] + 600
                args = [json.dumps(market), str(is_yes).lower(), str(TRADE_RAW), '9999',
                        'address(' + json.dumps(ACCOUNT) + ')', 'address(' + json.dumps(ACCOUNT) + ')', 'false', str(deadline)]
                quote = self.rpc.view('QuoteBuyWithPolicyJSON', ','.join(args), name + '-quote')
                vault = [route for route in quote['routes'] if route['venue'] == 'vault']
                self.expect(len(vault) == 1 and exact_raw(vault[0]['sharesRaw']) > 0, side + ' vault liquidity qualifies after sustained real depth history')
                self.state['observations'][name + '-quote'] = quote
                self.save()
            else:
                quote = self.state['observations'][name + '-quote']
                deadline = int(quote['deadline'])
            tx = self.native(name, self.buyer, 'router', 'BuyWithPolicy',
                             [market, is_yes, TRADE_RAW, exact_raw(quote['desiredSharesRaw']) * 99 // 100,
                              9999, ACCOUNT, False, deadline], TRADE_RAW)
            receipts = trusted_events(tx, realm_path('router'), 'TradeReceipt')
            self.expect(len(receipts) == 1, name + ' has one trusted executed route receipt')
            receipt = json.loads(receipts[0]['receipt'])
            vault = [route for route in receipt['routes'] if route['venue'] == 'vault']
            self.expect(len(vault) == 1 and exact_raw(vault[0]['sharesRaw']) == SHARES_PER_TRADE and
                        exact_raw(vault[0]['collateralRaw']) == TRADE_RAW,
                        name + ' spends the entire input at the balanced vault ask')
            after = self.position(self.maker, name + '-after')
            field = 'vaultYesRaw' if is_yes else 'vaultNoRaw'
            self.expect(exact_raw(before[field]) - exact_raw(after[field]) == exact_raw(vault[0]['sharesRaw']),
                        name + ' receipt reconciles the exact maker inventory decrease')
        earned = self.remember('openAccounting', lambda: self.accounting(self.maker, 'open-accounting'))
        self.expect(exact_raw(earned['yes']['saleProceedsRaw']) == exact_raw(earned['no']['saleProceedsRaw']) == TRADE_RAW,
                    'the sole maker receives the executed collateral on each side')
        self.expect(earned['rewardsRaw'] == '0', 'an open market does not label unfrozen incentives as earned rewards')
        self.native('close-market', self.buyer, 'pamm', 'CloseMarket', [market])
        self.native('freeze-budget', self.buyer, 'router', 'SettleRebalanceBudget', [market])
        closed = self.remember('closedAccounting', lambda: self.accounting(self.maker, 'closed-accounting'))
        self.expect(exact_raw(closed['yes']['rewardsRaw']) > 0 and exact_raw(closed['no']['rewardsRaw']) > 0,
                    'the closed market attributes funded incentives to both sides')
        self.expect(closed['saleProceedsRaw'] == earned['saleProceedsRaw'], 'freezing rewards does not reclassify sale proceeds')
        self.expect(exact_raw(closed['rewardsRaw']) == INCENTIVE_RAW and
                    exact_raw(closed['claimableRaw']) == 2 * TRADE_RAW + INCENTIVE_RAW,
                    'the sole maker earns the funded budget plus both sale invoices')
        self.state['phase'] = 'cooldown'
        self.save()

    def finish(self):
        market = self.state['marketId']
        before = self.remember('beforeWithdraw', lambda: self.accounting(self.maker, 'before-withdraw'))
        self.expect(before['cooldownRemaining'] == '0', 'the actual on-chain cooldown has fully elapsed')
        for side, is_yes in [('yes', True), ('no', False)]:
            self.native('withdraw-' + side, self.maker, 'router', 'WithdrawFromVaultWithDeadline',
                        [market, is_yes, 1 << 62, self.maker['address'], 0])
        accounting = self.remember('beforeClaim', lambda: self.accounting(self.maker, 'before-claim'))
        self.expect(all(accounting[field] == before[field] for field in ('claimableRaw', 'saleProceedsRaw', 'rewardsRaw')),
                    'withdrawal realization preserves the exact sale/reward breakdown')
        recipient_before = self.remember('recipientCoinsBefore', lambda: self.coins(self.buyer, 'recipient-coins-before'))
        tx = self.native('claim', self.maker, 'router', 'ClaimProceeds', [market, ACCOUNT])
        verify_claim_event(tx, market, self.maker['address'], ACCOUNT, accounting)
        self.expect(True, 'actual combined-claim event matches both sides, both categories, owner and distinct recipient')
        recipient_after = self.coins(self.buyer, 'recipient-coins-after')
        self.expect(recipient_after - recipient_before == exact_raw(accounting['claimableRaw']),
                    'the distinct recipient receives the exact sale proceeds plus funded rewards')
        final = self.position(self.maker, 'final-position')
        self.expect(all(final[key] == '0' for key in ('vaultYesRaw', 'vaultNoRaw', 'claimableRaw', 'saleProceedsRaw', 'rewardsRaw')),
                    'both vault inventories and all paid receivables are cleared')
        expected = 2 * VAULT_RAW - SHARES_PER_TRADE
        self.expect(exact_raw(final['walletYesRaw']) == exact_raw(final['walletNoRaw']) == expected,
                    'each final wallet balance equals the split less the sold shares')
        info = self.rpc.view('FrontendMarketJSON', json.dumps(market), 'final-market')
        for side, token in [('Yes', market), ('No', info['noId'])]:
            expression = realm_path('shares')+'.BalanceOf(address(' + json.dumps(self.maker['address']) + '),' + json.dumps(token) + ').String()'
            run = subprocess.run([self.key, 'query', 'vm/qeval_json', '-remote', self.args.rpc, '-data', expression],
                                 text=True, capture_output=True, env=self.env, check=True, timeout=60)
            (self.output / ('cli-final-' + side.lower() + '.log')).write_text(run.stdout + run.stderr)
            rows = re.findall(r'^data: (.+)$', run.stdout, re.M)
            if len(rows) != 1:
                raise ValueError('expected one independent CLI query result')
            values = json.loads(rows[0])['results']
            self.expect(len(values) == 1 and values[0]['V']['@type'] == '/gno.StringValue' and
                        values[0]['V']['value'] == final['wallet' + side + 'Raw'],
                        'independent gnokey query confirms exact final wallet ' + side.upper() + ' balance')
        final_head = self.head('completed')
        self.expect(final_head['time'] >= self.state['unlockAt'], 'completion is anchored after the required block time')
        self.state.update({'phase': 'complete', 'complete': True, 'completedAt': utc_now(),
                           'finalBlock': final_head, 'finalPosition': final, 'wait': None,
                           'elapsedBlockSeconds': final_head['time'] - self.state['windowStartedAt'],
                           'elapsedWallSeconds': int(time.time() - self.state['windowWallStartedAt'])})
        self.save()

    def advance(self):
        if self.state['phase'] == 'initialize':
            self.initialize()
        if self.state['phase'] == 'history-window':
            if not self.wait_for('sustained-depth-window', self.state['windowStartedAt'] + WINDOW_SECONDS,
                                 self.state['windowWallStartedAt'] + WINDOW_SECONDS):
                return False
            self.qualified_trades()
        if self.state['phase'] == 'cooldown':
            if not self.wait_for('withdrawal-and-claim-cooldown', self.state['unlockAt'],
                                 self.state['depositWallStartedAt'] + LOCK_SECONDS[self.args.cooldown]):
                return False
            self.finish()
        return self.state['complete'] is True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--rpc', default='http://127.0.0.1:26657')
    parser.add_argument('--manifest', type=Path, default=BUILD / 'deployment.json')
    parser.add_argument('--output', type=Path, default=BUILD / 'mature-vault-evidence')
    parser.add_argument('--cooldown', choices=sorted(LOCK_SECONDS), default='normal')
    parser.add_argument('--watch', action='store_true')
    parser.add_argument('--poll-seconds', type=int, default=30)
    args = parser.parse_args()
    if not 1 <= args.poll_seconds <= 60:
        parser.error('--poll-seconds must be between 1 and 60')
    run = Acceptance(args)
    while True:
        if run.advance():
            print('COMPLETE: real elapsed-time vault acceptance; evidence', run.checkpoint, flush=True)
            return 0
        if not args.watch:
            return 3
        time.sleep(args.poll_seconds)


if __name__ == '__main__':
    raise SystemExit(main())
