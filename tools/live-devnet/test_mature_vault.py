"""Exact accounting and no-premature-pass/no-resubmission acceptance guards."""
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

from mature_vault import Acceptance, pending_seconds, verify_accounting, verify_claim_event


def accounting():
    return {
        'schemaVersion': 1, 'accountingComplete': True,
        'claimableRaw': '22', 'saleProceedsRaw': '17', 'rewardsRaw': '5',
        'yes': {'accountingComplete': True, 'claimableRaw': '9', 'saleProceedsRaw': '7', 'rewardsRaw': '2'},
        'no': {'accountingComplete': True, 'claimableRaw': '13', 'saleProceedsRaw': '10', 'rewardsRaw': '3'},
    }


def claim_tx(recipient='recipient', realm='gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router'):
    fields = {'schemaVersion': '1', 'marketId': 'market', 'user': 'owner', 'recipient': recipient,
              'accountingComplete': 'true', 'amount': '22', 'saleProceedsRaw': '17', 'rewardsRaw': '5',
              'yesSaleProceedsRaw': '7', 'noSaleProceedsRaw': '10', 'yesRewardsRaw': '2', 'noRewardsRaw': '3'}
    event = {'pkg_path': realm, 'type': 'ProceedsClaimed', 'attrs': [{'key': k, 'value': v} for k, v in fields.items()]}
    return {'tx_result': {'ResponseBase': {'Events': [event], 'Error': None}}}


class MatureVaultAcceptanceTests(unittest.TestCase):
    def test_both_wall_and_chain_time_must_elapse(self):
        self.assertEqual(pending_seconds(1800, 1800, 1800, 1800), 0)
        self.assertEqual(pending_seconds(1800, 1799.2, 1800, 1800), 1)
        self.assertEqual(pending_seconds(1700, 2000, 1800, 1800), 100)
        self.assertEqual(pending_seconds(2000, 1700, 1800, 1800), 100)

    def test_categories_reconcile_both_sides_and_total(self):
        verify_accounting(accounting())
        for bad in ('parent', 'side', 'legacy', 'noncanonical'):
            view = accounting()
            if bad == 'parent':
                view['saleProceedsRaw'] = '18'
            elif bad == 'side':
                view['yes']['rewardsRaw'] = '3'
            elif bad == 'legacy':
                view.update(accountingComplete=False, saleProceedsRaw=None, rewardsRaw=None)
            else:
                view['claimableRaw'] = '022'
            with self.subTest(bad=bad), self.assertRaises((ValueError, AssertionError)):
                verify_accounting(view)

    def test_claim_requires_trusted_event_and_actual_recipient(self):
        verify_claim_event(claim_tx(), 'market', 'owner', 'recipient', accounting())
        for tx in [claim_tx('other'), claim_tx(realm='gno.land/r/untrusted/router')]:
            with self.assertRaises(AssertionError):
                verify_claim_event(tx, 'market', 'owner', 'recipient', accounting())
        tx = claim_tx()
        tx['tx_result']['ResponseBase']['Events'][0]['attrs'].append({'key': 'amount', 'value': '22'})
        with self.assertRaises(ValueError):
            verify_claim_event(tx, 'market', 'owner', 'recipient', accounting())

    def test_unknown_submission_is_never_retried(self):
        with tempfile.TemporaryDirectory() as directory:
            run = object.__new__(Acceptance)
            run.output = Path(directory)
            run.state = {'actions': {'claim': {'caller': 'owner', 'arguments': ['call'],
                                              'status': 'submitting', 'expectedError': None}}}
            run.save = Mock()
            run.rpc = Mock()
            with patch('mature_vault.subprocess.Popen') as signer:
                with self.assertRaisesRegex(RuntimeError, 'No automatic retry'):
                    run.sign('claim', {'address': 'owner'}, ['call'])
                signer.assert_not_called()
                run.rpc.transaction.assert_not_called()

    def test_confirmed_submission_is_looked_up_without_signing_again(self):
        with tempfile.TemporaryDirectory() as directory:
            run = object.__new__(Acceptance)
            run.output = Path(directory)
            run.state = {'actions': {'claim': {'caller': 'owner', 'arguments': ['call'], 'expectedError': None,
                                              'status': 'confirmed', 'hash': 'A' * 64, 'feeRaw': '1', 'gasWanted': '100'}}}
            run.save = Mock()
            run.rpc = SimpleNamespace(transaction=Mock(return_value={
                'height': '42', 'tx_result': {'ResponseBase': {'Error': None, 'Events': []}}}))
            with patch('mature_vault.subprocess.Popen') as signer, \
                    patch('mature_vault.included_fee', return_value={'gasFeeRaw': '1', 'gasWantedRaw': '100'}):
                run.sign('claim', {'address': 'owner'}, ['call'])
                signer.assert_not_called()
                run.rpc.transaction.assert_called_once_with('A' * 64, 'claim-tx')

    def test_pending_phases_cannot_be_recorded_complete(self):
        for phase in ('history-window', 'cooldown'):
            run = object.__new__(Acceptance)
            run.state = {'phase': phase, 'complete': False, 'windowStartedAt': 0, 'windowWallStartedAt': 0,
                         'unlockAt': 21600, 'depositWallStartedAt': 0}
            run.args = SimpleNamespace(cooldown='normal')
            run.wait_for = Mock(return_value=False)
            run.qualified_trades = Mock()
            run.finish = Mock()
            self.assertFalse(run.advance())
            self.assertFalse(run.state['complete'])
            run.qualified_trades.assert_not_called()
            run.finish.assert_not_called()


if __name__ == '__main__':
    unittest.main()
