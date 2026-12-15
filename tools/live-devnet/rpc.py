"""Small independent JSON-RPC client for fixture evidence and receipt checks."""
import base64
import hashlib
import json
import re
import urllib.request
from pathlib import Path
from common import realm_path

def hash_hex(value):
    if re.fullmatch(r'[0-9a-fA-F]{64}', value):
        return value.upper()
    raw = base64.b64decode(value, validate=True)
    if len(raw) != 32:
        raise ValueError('invalid transaction or block hash')
    return raw.hex().upper()

def response_data(result):
    response = result.get('response', result)['ResponseBase']
    if response['Error'] is not None:
        raise ValueError(response['Error'])
    return base64.b64decode(response['Data'] or '', validate=True)

def json_view(result):
    typed = json.loads(response_data(result))
    values = typed['results'] if isinstance(typed, dict) else typed
    if len(values) != 1 or values[0]['V']['@type'] != '/gno.StringValue':
        raise ValueError('expected one typed Gno string')
    return json.loads(values[0]['V']['value'])

def text_view(result):
    typed = json.loads(response_data(result))
    values = typed['results'] if isinstance(typed, dict) else typed
    if len(values) != 1 or values[0]['V']['@type'] != '/gno.StringValue':
        raise ValueError('expected one typed Gno string')
    return values[0]['V']['value']

class RPC:
    def __init__(self, url, output):
        self.url, self.output = url, Path(output)
        self.output.mkdir(parents=True, exist_ok=True)
        self.opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

    def call(self, method, params, name):
        payload = {'jsonrpc':'2.0','id':name,'method':method,'params':params}
        request = urllib.request.Request(self.url, json.dumps(payload).encode(), {'Content-Type':'application/json'})
        with self.opener.open(request, timeout=60) as response:
            body = json.load(response)
        (self.output/(name+'.json')).write_text(json.dumps(body, indent=2)+'\n')
        if body.get('error'):
            raise ValueError(body['error'])
        return body['result']

    def query(self, expression, name):
        return self.call('abci_query', {'path':'vm/qeval_json', 'data':base64.b64encode(expression.encode()).decode(),
                                     'height':'0', 'prove':False}, name)

    def view(self, function, arguments, name):
        return json_view(self.query(realm_path('router')+'.'+function+'('+arguments+')', name))

    def transaction(self, tx_hash, name):
        encoded = base64.b64encode(bytes.fromhex(tx_hash)).decode()
        result = self.call('tx', {'hash':encoded, 'prove':False}, name)
        if hash_hex(result['hash']) != tx_hash or hashlib.sha256(base64.b64decode(result['tx'])).hexdigest().upper() != tx_hash:
            raise ValueError('transaction hash does not bind the returned transaction')
        return result
