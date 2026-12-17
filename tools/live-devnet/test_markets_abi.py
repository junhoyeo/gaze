"""Offline check: every wallet route in r/gaze/markets binds a real entry point.

The Gno tests in r/gaze/markets/review_test.gno pin the exact link a review
page builds. This test pins their expected parameter lists to the function
signatures in the target realm, so a rename or a new required parameter fails
here instead of in a signed transaction.
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
MARKETS = ROOT / 'r/gaze/markets/review_test.gno'
CASE = re.compile(r'\{"(?P<route>[^"]+)",\s*"(?P<query>[^"]*)",\s*"(?P<params>[^"]*)",\s*"(?P<args>[^"]*)",\s*"(?P<send>[^"]*)",\s*(?P<payee>true|false)\}')


RECIPIENT = re.compile(r' (to|receiver) ')


def signature(realm, function):
    """Return parameter names after cur, from the Gno source of the realm."""
    pattern = re.compile(r'^func ' + function + r'\(cur realm,\s*(?P<params>.*?)\)\s*(?:\(|\*|string|\{)', re.M | re.S)
    for path in sorted((ROOT / 'r/gaze' / realm).glob('*.gno')):
        if path.name.endswith('_test.gno'):
            continue
        match = pattern.search(path.read_text())
        if match:
            # "a, b int64" declares two names: a bare name takes the next type.
            declared, pending = [], []
            for group in match.group('params').split(','):
                words = group.split()
                if len(words) >= 2:
                    declared += pending + [words[0]]
                    pending = []
                elif words:
                    pending.append(words[0])
            return declared
    raise AssertionError(f'{realm}.{function} not found')


class WalletRoutesMatchEntryPoints(unittest.TestCase):
    def test_every_route_matches_the_realm_source(self):
        source = MARKETS.read_text()
        cases = [m.groupdict() for m in CASE.finditer(source)]
        self.assertEqual(len(cases), 26, 'the review table changed; update the expected function list below')
        seen = set()
        for case in cases:
            realm, function = case['route'].split('/')[:2]
            seen.add(realm + '.' + function)
            with self.subTest(route=case['route']):
                declared = signature(realm, function)
                self.assertEqual(sorted(declared), sorted(case['params'].split()),
                                 f'{realm}.{function} parameters changed')
                linked = [pair.split('=')[0] for pair in case['args'].split('&')]
                self.assertEqual(sorted(linked), sorted(declared))
        # Every function the realm can link to has a row.
        for expected in ('router.BuyUnified', 'router.SellUnified', 'router.MintAndVaultWithDeadline',
                         'router.DepositToVaultWithDeadline', 'router.WithdrawFromVaultWithDeadline',
                         'router.ClaimProceeds', 'pamm.Claim', 'pamm.ClaimAmount', 'orderbook.CreateBidPool',
                         'orderbook.DepositShares', 'orderbook.WithdrawFromPool', 'orderbook.WithdrawFromBidPool',
                         'orderbook.MigrateAskPosition', 'orderbook.MigrateBidPosition', 'orderbook.ClaimProceeds',
                         'orderbook.ClaimBidShares', 'orderbook.ExitDepletedAskPool', 'orderbook.ExitDepletedBidPool',
                         'pmrouter.MakeOrder', 'pmrouter.ReplaceOrder', 'pmrouter.CancelOrder',
                         'pmrouter.ClaimProceeds', 'pmrouter.PruneExpiredOrders'):
            self.assertIn(expected, seen)

    def test_only_pamm_keeps_an_explicit_recipient(self):
        for m in CASE.finditer(MARKETS.read_text()):
            realm = m.group('route').split('/')[0]
            self.assertEqual(m.group('payee') == 'true', realm == 'pamm', m.group('route'))
            if realm != 'pamm' and RECIPIENT.search(' ' + m.group('params') + ' '):
                self.assertRegex(m.group('args'), r'(^|&)(to|receiver)=(&|$)', m.group('route') + ' must bind its recipient to empty')

    def test_recipient_binding_matches_receiver_or_caller(self):
        """Each empty-bound entry point resolves its recipient with ReceiverOrCaller."""
        delegates = {'DepositToVaultWithDeadline': 'depositFrom', 'WithdrawFromVaultWithDeadline': 'withdrawFor',
                     'MakeOrder': 'placeOrder', 'SellUnified': 'executeSweptSell'}
        checked = set()
        for m in CASE.finditer(MARKETS.read_text()):
            realm, function = m.group('route').split('/')[:2]
            if realm == 'pamm' or not RECIPIENT.search(' ' + m.group('params') + ' '):
                continue
            text = ''.join(p.read_text() for p in (ROOT / 'r/gaze' / realm).glob('*.gno') if not p.name.endswith('_test.gno'))
            body = re.search(r'^func ' + delegates.get(function, function) + r'\(.*?^}', text, re.M | re.S).group(0)
            self.assertIn('ReceiverOrCaller', body, f'{realm}.{function} does not resolve an empty recipient')
            checked.add(realm + '.' + function)
        self.assertIn('pmrouter.MakeOrder', checked)
        self.assertIn('router.BuyUnified', checked)

    def test_entries_without_a_recipient_have_none_in_the_link(self):
        for m in CASE.finditer(MARKETS.read_text()):
            if not RECIPIENT.search(' ' + m.group('params') + ' '):
                self.assertNotRegex(m.group('args'), r'(^|&)(to|receiver)=', m.group('route'))


if __name__ == '__main__':
    unittest.main()
