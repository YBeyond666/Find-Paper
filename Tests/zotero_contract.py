"""Offline HTTP contract probes. These are not end-to-end tests of a Zotero release."""
from email.message import Message
from io import BytesIO
import json
from pathlib import Path
import tempfile
from unittest.mock import patch
from urllib.parse import parse_qs
from urllib.error import HTTPError

from regression import fails
import worker

import zotero_local


def run(pdf):
    class Reply(BytesIO):
        def __init__(self, body, has_id):
            super().__init__(json.dumps(body).encode() if body is not None else b'')
            self.headers = Message()
            self.headers['Content-Type'] = 'application/json'
            self.headers['Zotero-API-Version'] = '3'
            if has_id:
                self.headers['Zotero-Server-ID'] = 'fixture-server'

    with tempfile.TemporaryDirectory() as folder, patch.object(zotero_local, 'STATE', Path(folder)), \
            patch.object(zotero_local.urllib.request, 'build_opener') as client:
        opener = client.return_value
        opener.open.return_value = Reply({}, False)
        try:
            zotero_local.Zotero()
        except RuntimeError as error:
            assert 'Zotero 10' in str(error)
        else:
            raise AssertionError('A read-only endpoint must not enable the filing queue')
        assert opener.open.call_count == 1
        print('PASS local API v3 without server ID is refused before authorization or writes')

        opener.open.side_effect = [Reply({}, False), Reply([], False)]
        read = zotero_local.Zotero(allow_read_only=True)
        assert read.collections() == [] and read.access() == 'readonly'
        fails(read.authorize, RuntimeError)
        invalid = Reply({}, True)
        invalid.headers.replace_header('Zotero-API-Version', '2')
        opener.open.side_effect = [invalid]
        fails(zotero_local.Zotero, RuntimeError)
        print('PASS API v3 read-only preview never requests authorization, mismatched API rejected')

        steps = [
            ('GET', '/api/', {}),
            ('GET', '/api/users/0/collections', [{'key': 'TARGET01', 'data': {'name': 'Lab'}}]),
            ('GET', '/api/users/0/collections/TARGET01', {'key': 'TARGET01', 'data': {'name': 'Lab'}}),
            ('POST', '/api/local/authorize', {'key': 'fixture-key', 'remember': False}),
            ('POST', '/api/users/0/items', {'successful': {'0': {'key': 'PARENT01'}}}),
            ('GET', '/api/users/0/items/PARENT01/children', []),
            ('POST', '/api/users/0/items', {'successful': {'0': {'key': 'ATTACH01'}}}),
            ('POST', '/api/users/0/items/ATTACH01/file', {'url': '/api/local/uploads/mock',
                'uploadKey': 'mock', 'prefix': '', 'suffix': '', 'contentType': 'application/pdf'}),
            ('POST', '/api/local/uploads/mock', None),
            ('POST', '/api/users/0/items/ATTACH01/file', None),
        ]
        def respond(req, timeout):
            method, path, response = steps.pop(0)
            assert req.get_method() == method and req.selector.split('?')[0] == path
            headers = {k.lower(): v for k, v in req.header_items()}
            assert headers['zotero-api-version'] == '3'
            if path != '/api/':
                assert headers['zotero-server-id'] == 'fixture-server'
            if method == 'GET':
                assert 'zotero-api-key' not in headers
            if method == 'POST' and '/uploads/' not in path:
                assert headers['zotero-server-id'] == 'fixture-server'
                if path != '/api/local/authorize':
                    assert headers['zotero-api-key'] == 'fixture-key'
            if path.endswith('/file'):
                assert headers['if-none-match'] == '*'
                form = parse_qs(req.data.decode())
                if steps:
                    assert int(form['filesize'][0]) == len(pdf)
                else:
                    assert form == {'upload': ['mock']}
            if '/uploads/' in path:
                assert req.data == pdf and 'zotero-api-key' not in headers
            return Reply(response, True)

        opener.open.side_effect = respond
        client = zotero_local.Zotero()
        assert client.has_collection('TARGET01') and client.access() == 'pending'
        assert client.confirm_collection('TARGET01') and client.access() == 'pending'
        parent = client.create({'itemType': 'journalArticle', 'title': 'Fixture'})
        assert client.attach(parent, '原文PDF', 'test.pdf', pdf) == 'ATTACH01'
        assert not steps and not client.key_path.exists()
        print('PASS local API v3 server identity, authorization, creation and three-phase file upload')

        assert client.access() == 'verified'

        def conflict(code):
            return HTTPError('http://localhost/api/', code, 'conflict', {}, None)

        new = Reply({}, True)
        new.headers.replace_header('Zotero-Server-ID', 'different')
        opener.open.side_effect = [conflict(412), new]
        fails(lambda: client.get_item('ITEM0001'), zotero_local.LibraryChanged)
        opener.open.side_effect = [conflict(412), Reply({}, True)]
        try:
            client.get_item('ITEM0001')
        except HTTPError as error:
            assert '版本冲突' in worker.error_message(error)
        else:
            raise AssertionError('Version conflict not reported')
        opener.open.side_effect = [conflict(428)]
        try:
            client.get_item('ITEM0001')
        except RuntimeError as error:
            assert '428' in str(error) and '请求头' in str(error)
        else:
            raise AssertionError('Missing precondition not reported')
        print('PASS 412 rechecks library, version conflict differs from 428 missing precondition')

        opener.open.side_effect = [Reply({}, True), conflict(401), conflict(403)]
        client.key_path.write_text('expired')
        stale = zotero_local.Zotero()
        assert stale.access() == 'cached'
        fails(lambda: stale.write('/api/users/0/items', data=[]), RuntimeError)
        assert stale.access() == 'pending' and not stale.key_path.exists()
        print('PASS expired credentials revoked and declined authorization cannot be reported as verified')
