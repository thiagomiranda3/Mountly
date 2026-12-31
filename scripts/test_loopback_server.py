"""Exercise real HTTP and S3 on dynamic ports with reverse DNS unavailable."""

from contextlib import closing
from http.server import BaseHTTPRequestHandler
import unittest
from unittest.mock import patch

import boto3
from botocore.config import Config

from fixtures import moto_listener
from loopback_server import ThreadingHTTPServer

HOST = "127.0.0.1"


class LoopbackTests(unittest.TestCase):
    def test_reject_public_bind(self):
        with self.assertRaises(ValueError):
            ThreadingHTTPServer(("0.0.0.0", 0), BaseHTTPRequestHandler)

    def test_http_port(self):
        with patch("socket.getfqdn", side_effect=AssertionError("Unexpected lookup")) as lookup:
            with ThreadingHTTPServer((HOST, 0), BaseHTTPRequestHandler) as server:
                self.assertGreater(server.server_port, 0)
                self.assertEqual((server.server_name, server.server_port), server.socket.getsockname())
            lookup.assert_not_called()

    def test_moto_publication(self):
        with patch("socket.getfqdn", side_effect=AssertionError("Unexpected lookup")) as lookup:
            with moto_listener(HOST) as port:
                self.assertGreater(port, 0)
                with closing(boto3.client(
                    "s3", region_name="us-east-1", endpoint_url=f"http://{HOST}:{port}",
                    aws_access_key_id="fixture", aws_secret_access_key="test-only",
                    config=Config(proxies={}, connect_timeout=3, read_timeout=3,
                                  retries={"max_attempts": 0}),
                )) as s3:
                    args = {"Bucket": "loopback-test", "Key": "two words/ação.bin"}
                    s3.create_bucket(Bucket=args["Bucket"])
                    s3.put_object(**args, Body=b"\x00\xff", IfNoneMatch="*")
                    with s3.get_object(**args)["Body"] as body:
                        self.assertEqual(body.read(), b"\x00\xff")
            lookup.assert_not_called()


if __name__ == "__main__":
    unittest.main()
