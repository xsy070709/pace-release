"""Exercise attachment storage through the loopback HTTPS service."""

import hashlib
import io
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import unittest
import uuid
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from urllib.error import HTTPError
from urllib.request import Request
from unittest.mock import patch
from wsgiref.util import setup_testing_defaults

from pace.cloud import create_app

from tests import test_cloud_sync as sync_tests


@unittest.skipUnless(shutil.which("openssl"), "OpenSSL is needed to generate a test certificate")
class CloudAttachmentHTTPTests(unittest.TestCase):
    setUp = sync_tests.CloudSyncHTTPTests.setUp
    start_server = sync_tests.CloudSyncHTTPTests.start_server
    stop_server = sync_tests.CloudSyncHTTPTests.stop_server
    request = sync_tests.CloudSyncHTTPTests.request
    login = sync_tests.CloudSyncHTTPTests.login
    page = sync_tests.CloudSyncHTTPTests.page
    write = sync_tests.CloudSyncHTTPTests.write

    def binary(self, method, digest, token, data=None, content_type="application/octet-stream"):
        headers = {"Authorization": f"Bearer {token}"}
        if data is not None:
            headers["Content-Type"] = content_type
        req = Request(f"{self.url}/v1/attachments/{digest}", data=data, headers=headers, method=method)
        try:
            response = self.opener.open(req, timeout=15)
        except HTTPError as error:
            response = error
        with response:
            return response.status, response.headers, response.read()

    @staticmethod
    def note(digest, *, note_id=None, base=0, filename="image.png"):
        return {
            "op_id": str(uuid.uuid4()), "kind": "note", "id": note_id or str(uuid.uuid4()),
            "base_version": base,
            "payload": {"schema": 2, "title": "picture", "folder": 0, "rows": [
                {"text": "hello"}, {"kind": "attachment", "media": "image", "sha256": digest, "filename": filename}]},
        }

    def test_upload_download_integrity_auth_and_reference_lifecycle(self):
        content = b"\x89PNG\r\nsynthetic image\0"
        digest = hashlib.sha256(content).hexdigest()
        epoch = self.page(self.alice1)[1]["epoch"]
        self.assertEqual(self.binary("GET", digest, self.bob)[0], 404)
        self.assertEqual(self.binary("PUT", digest, self.alice1, b"tampered")[0], 422)
        status, _, body = self.binary("PUT", digest, self.alice1, content)
        self.assertEqual((status, json.loads(body)), (201, {"sha256": digest, "size": len(content)}))
        status, _, body = self.binary("PUT", digest, self.alice2, content)
        self.assertEqual((status, json.loads(body)), (200, {"sha256": digest, "size": len(content)}))
        status, headers, downloaded = self.binary("GET", digest, self.alice2)
        self.assertEqual((status, downloaded), (200, content))
        self.assertEqual(headers.get_content_type(), "application/octet-stream")
        self.assertEqual(headers.get("Cache-Control"), "no-store")
        self.assertEqual(headers.get("X-Content-Type-Options"), "nosniff")
        self.assertEqual(self.binary("GET", digest, self.bob)[0], 404)

        note = self.note(digest)
        self.assertEqual(self.write(self.alice1, epoch, note)[1]["results"][0]["status"], "applied")
        second_note = self.note(digest)
        self.assertEqual(self.write(self.alice2, epoch, second_note)[1]["results"][0]["status"], "applied")
        self.assertEqual(self.binary("DELETE", digest, self.alice2)[0], 409)
        self.assertEqual(self.write(self.bob, epoch, self.note(digest))[0], 409)
        downgrade = sync_tests.mutation(note["id"], base=1)
        self.assertEqual(self.write(self.alice2, epoch, downgrade)[0], 409)
        edited = self.note(digest, note_id=note["id"], base=1)
        edited["payload"]["rows"] = [{"text": "removed attachment"}]
        self.assertEqual(self.write(self.alice2, epoch, edited)[1]["results"][0]["status"], "applied")
        self.assertEqual(self.binary("DELETE", digest, self.alice1)[0], 409)
        removed_note = {**second_note, "op_id": str(uuid.uuid4()), "base_version": 1, "payload": None}
        self.assertEqual(self.write(self.alice2, epoch, removed_note)[1]["results"][0]["status"], "applied")
        self.assertEqual(self.binary("DELETE", digest, self.alice1)[0], 204)
        self.assertEqual(self.binary("DELETE", digest, self.alice1)[0], 204)
        self.assertEqual(self.binary("GET", digest, self.alice1)[0], 404)

    def test_missing_or_unsafe_attachment_rejected_without_partial_write(self):
        epoch = self.page(self.alice1)[1]["epoch"]
        digest = hashlib.sha256(b"missing").hexdigest()
        valid = sync_tests.mutation()
        self.assertEqual(self.write(self.alice1, epoch, valid, self.note(digest))[0], 409)
        self.assertEqual(self.page(self.alice1)[1]["changes"], [])
        for filename in ("../secret.txt", "C:\\private\\secret.txt", "x\r\nInjected: y"):
            with self.subTest(filename=filename):
                self.assertEqual(self.write(self.alice1, epoch, self.note(digest, filename=filename))[0], 400)
        self.assertEqual(self.binary("PUT", digest, self.alice1, b"")[0], 400)
        self.assertEqual(self.binary("PUT", digest, self.alice1, b"missing", "text/html")[0], 415)
        self.assertEqual(self.binary("GET", digest.upper(), self.alice1)[0], 400)

    def test_quota_and_oversize_at_wsgi_entry(self):
        app = create_app(self.db)

        def put(data, declared=None):
            digest = hashlib.sha256(data).hexdigest()
            env = {"PATH_INFO": "/v1/attachments/" + digest, "REQUEST_METHOD": "PUT", "QUERY_STRING": ""}
            setup_testing_defaults(env)
            env.update({"wsgi.input": io.BytesIO(data), "CONTENT_TYPE": "application/octet-stream",
                        "CONTENT_LENGTH": str(len(data) if declared is None else declared),
                        "HTTP_AUTHORIZATION": "Bearer " + self.alice1})
            status = []
            response = app(env, lambda value, headers, exc_info=None: status.append(value))
            b"".join(response)
            return int(status[0].split()[0])

        self.assertEqual(put(b"x", declared=8 * 1024 * 1024 + 1), 413)
        with patch("pace.cloud_attachments.MAX_STORAGE_BYTES", 4):
            self.assertEqual(put(b"abcd"), 201)
            self.assertEqual(put(b"abcd"), 200)
            self.assertEqual(put(b"e"), 413)

    def test_concurrent_reference_and_delete_are_atomic(self):
        epoch = self.page(self.alice1)[1]["epoch"]
        content = b"race-content"
        digest = hashlib.sha256(content).hexdigest()
        self.assertEqual(self.binary("PUT", digest, self.alice1, content)[0], 201)
        note = self.note(digest)
        with ThreadPoolExecutor(max_workers=2) as pool:
            write = pool.submit(self.write, self.alice1, epoch, note)
            delete = pool.submit(self.binary, "DELETE", digest, self.alice2)
            write_result, delete_result = write.result(), delete.result()
        self.assertIn((write_result[0], delete_result[0]), ((200, 409), (409, 204)))
        if write_result[0] == 200:
            self.assertEqual(self.binary("GET", digest, self.alice1)[2], content)
        else:
            self.assertEqual(self.page(self.alice1)[1]["changes"], [])

    def test_storage_corruption_is_not_served_as_valid_content(self):
        content = b"original attachment"
        digest = hashlib.sha256(content).hexdigest()
        self.assertEqual(self.binary("PUT", digest, self.alice1, content)[0], 201)
        with closing(sqlite3.connect(self.db)) as db, db:
            db.execute("UPDATE attachment_blobs SET data = ? WHERE username = ? AND sha256 = ?",
                       (b"changed attachment", "alice", digest))
        self.assertEqual(self.binary("GET", digest, self.alice2)[0], 503)

    def test_orphan_collection_is_bounded_and_preserves_references_and_retries(self):
        epoch = self.page(self.alice1)[1]["epoch"]
        referenced = b"referenced"
        retry = b"retry"
        protected = hashlib.sha256(referenced).hexdigest()
        retry_hash = hashlib.sha256(retry).hexdigest()
        for digest, content in ((protected, referenced), (retry_hash, retry)):
            self.assertEqual(self.binary("PUT", digest, self.alice1, content)[0], 201)
        self.assertEqual(self.write(self.alice1, epoch, self.note(protected))[0], 200)
        with closing(sqlite3.connect(self.db)) as db, db:
            db.execute("UPDATE attachment_blobs SET staged_at = 0 WHERE username = ?", ("alice",))
            for index in range(33):
                data = f"old orphan {index}".encode()
                db.execute("INSERT INTO attachment_blobs VALUES (?,?,?,0)",
                           ("alice", hashlib.sha256(data).hexdigest(), data))
        self.assertEqual(self.binary("PUT", retry_hash, self.alice2, retry)[0], 200)
        code, result = self.request("POST", "/v1/attachments/gc", token=self.alice1)
        self.assertEqual((code, result), (200, {"deleted": 32}))
        self.assertEqual(self.binary("GET", protected, self.alice1)[2], referenced)
        self.assertEqual(self.binary("GET", retry_hash, self.alice1)[2], retry)
        self.assertEqual(self.request("POST", "/v1/attachments/gc", token=self.alice1),
                         (200, {"deleted": 1}))

    def test_backup_restore_preserves_content_and_reference(self):
        epoch = self.page(self.alice1)[1]["epoch"]
        content = b"backup attachment"
        digest = hashlib.sha256(content).hexdigest()
        self.assertEqual(self.binary("PUT", digest, self.alice1, content)[0], 201)
        self.assertEqual(self.write(self.alice1, epoch, self.note(digest))[0], 200)
        environment = {**os.environ, "PACE_CLOUD_DB": str(self.db)}
        backup = subprocess.run([sys.executable, str(sync_tests.SCRIPTS / "backup.py")],
                                env=environment, capture_output=True, check=True).stdout
        self.stop_server()
        subprocess.run([sys.executable, str(sync_tests.SCRIPTS / "restore.py")],
                       env=environment, input=backup, capture_output=True, check=True)
        self.start_server()
        self.assertEqual(self.binary("GET", digest, self.alice1)[0], 401)
        fresh = self.login("alice")
        self.assertEqual(self.binary("GET", digest, fresh)[2], content)
        self.assertEqual(self.binary("DELETE", digest, fresh)[0], 409)


if __name__ == "__main__":
    unittest.main()
