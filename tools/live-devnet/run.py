#!/usr/bin/env python3
"""Keep one local node alive while the browser reloads; no file watching."""
import argparse
import os
from common import ROOT, BUILD, environment

parser = argparse.ArgumentParser()
parser.add_argument('--listen', default='127.0.0.1:26657')
parser.add_argument('--wallet', action='append', default=[], help='disposable Adena address to premine; repeatable')
args = parser.parse_args()
command = [str(BUILD/'bin/gnodev'), 'local', '--no-web', '--no-watch', '-unsafe-api=false',
           '-empty-blocks', '-chain-id', 'gaze-local', '-node-rpc-listener', args.listen]
for account in args.wallet:
    command += ['-add-account', account+'=1000000000000ugnot']
command.append(str(ROOT))
os.execve(command[0], command, environment())
