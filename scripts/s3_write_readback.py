"""Count S3 directory reads and inject missing or ambiguous paths after a PUT."""
import argparse
from http.server import BaseHTTPRequestHandler
from loopback_server import ThreadingHTTPServer
import os
import subprocess
from threading import Thread
import time
import unicodedata
from urllib.parse import parse_qs, unquote, urlsplit
from xml.sax.saxutils import escape


class Case:
    def __init__(self, name):
        self.name = name
        self.depth = int(name[-1])
        self.data = b"" if name.startswith("empty") else b"proof bytes"
        self.prefixes = ["root/" + name + "/"]
        for i in range(self.depth):
            self.prefixes.append(self.prefixes[-1] + f"Café {i}/")
        self.key = self.prefixes[-1] + "résumé +.bin"
        self.operations = []
        self.published = False
        self.read = False

    @staticmethod
    def contents(key, size, tag):
        return (f"<Contents><Key>{escape(key)}</Key><Size>{size}</Size>"
                f"<LastModified>2026-05-08T10:00:00Z</LastModified>"
                f"<ETag>{tag}</ETag></Contents>")

    def verify(self):
        # The first and last walks must see each component. The content
        # proof is pinned to the exact key between two independent reads.
        assert self.operations.count("PUT") == 1
        walk = list(range(self.depth + 1))
        before = walk + ["PUT", self.depth]
        if self.name.startswith(("good", "emptygood")):
            expected = before + (["GET"] if self.data else []) + walk
        elif self.name.startswith(("absent", "alias", "moved", "file")):
            expected = before + ["GET", 0, 1]
        elif self.name.startswith("tamper"):
            expected = before + ["GET"]
        elif self.name.startswith("changed"):
            expected = before + ["GET"] + walk
        else:
            expected = before
        assert self.operations == expected, (self.name, self.operations, expected)

    def listing(self, prefix, token=""):
        assert not token
        n = self.prefixes.index(prefix)
        self.operations.append(n)
        rows = ""
        if n < self.depth:
            child = self.prefixes[n + 1]
            if self.read and n == 1:
                if self.name.startswith("absent"):
                    child = ""
                if self.name.startswith("file"):
                    rows = self.contents(child[:-1], 123, '"replaced"')
                    child = ""
                if self.name.startswith("alias"):
                    other = unicodedata.normalize("NFD", child)
                    rows = f"<CommonPrefixes><Prefix>{other}</Prefix></CommonPrefixes>"
                if self.name.startswith("moved"):
                    child = unicodedata.normalize("NFD", child)
            if child:
                rows += f"<CommonPrefixes><Prefix>{child}</Prefix></CommonPrefixes>"
        elif self.published:
            tag = '"revision-1"'
            size = len(self.data)
            key = self.key
            if "noversion" in self.name:
                tag = ""
            if "blank" in self.name:
                tag = '""'
            if "weak" in self.name:
                tag = 'W/"revision-1"'
            if self.name.startswith("changed") and self.read:
                tag = '"revision-2"'
            if self.name.startswith("sibling"):
                key += ".unrelated"
            if self.name.startswith("different"):
                size += 1
            if self.name.startswith("foreign"):
                key = unicodedata.normalize("NFD", key)
            rows = self.contents(key, size, tag)
        return (f"<ListBucketResult><Name>readback</Name><Prefix>{prefix}</Prefix>"
                f"<Delimiter>/</Delimiter>{rows}<IsTruncated>false</IsTruncated></ListBucketResult>").encode()


class Paged(Case):
    """Require complete preflight and final walks, including pages after the target."""
    count = 6

    def __init__(self, name):
        super().__init__(name)
        self.hit = self.count if "last" in name else 3 if "middle" in name else 1
        self.confirming = False

    def listing(self, prefix, token=""):
        n = self.prefixes.index(prefix)
        if n != self.depth:
            assert not token
            if not n and self.published:
                self.confirming = True
            return super().listing(prefix)
        page = 1 if not token else int(token.removeprefix("page: ").removesuffix("+/="))
        assert (not token or token == f"page: {page}+/=") and 1 <= page <= self.count
        self.operations.append(f"P{page}")
        following = f"page: {page + 1}+/=" if page < self.count else ""
        if self.published and not self.confirming and "earlyloop" in self.name and page == 2:
            following = token
        label = ("a" if page <= self.hit else "z") + str(page)
        rows = self.contents(prefix + label, 17, '"other"')
        if self.published and page == self.hit:
            rows += self.contents(self.key, len(self.data), '"revision-1"')
        if self.confirming and page == self.count:
            if "latealias" in self.name:
                other = prefix + unicodedata.normalize("NFD", "résumé +.bin")
                rows += self.contents(other, len(self.data), '"revision-1"')
            elif "lateduplicate" in self.name:
                rows += self.contents(self.key, len(self.data), '"revision-1"')
            elif "lateloop" in self.name:
                following = token
        truncated = "true" if following else "false"
        return (f"<ListBucketResult><Name>readback</Name><Prefix>{prefix}</Prefix>"
                f"<Delimiter>/</Delimiter>{rows}<IsTruncated>{truncated}</IsTruncated>"
                f"<ContinuationToken>{token}</ContinuationToken>"
                f"<NextContinuationToken>{following}</NextContinuationToken></ListBucketResult>").encode()

    def verify(self):
        pages = [f"P{n}" for n in range(1, self.count + 1)]
        walk = list(range(self.depth)) + pages
        expected = walk + ["PUT"]
        if "earlyloop" in self.name:
            expected += pages[:2]
        else:
            expected += pages[:self.hit] + (["GET"] if self.data else []) + walk
        assert self.operations == expected, (self.name, self.operations, expected)


class Server(ThreadingHTTPServer):
    def handle_error(self, request, client_address):
        self.failed = True
        super().handle_error(request, client_address)


class Service(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def reply(self, code, body=b"", **headers):
        self.send_response(code)
        self.send_header("Content-Length", str(len(body)))
        for key, value in headers.items():
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(body)

    def file(self):
        url = urlsplit(self.path)
        assert not url.query
        key = unquote(url.path).removeprefix("/readback/")
        case = self.server.cases[key.split("/")[1]]
        assert key == case.key
        return case

    def do_PUT(self):
        case = self.file()
        assert not case.published and self.headers["If-None-Match"] == "*"
        assert self.rfile.read(int(self.headers["Content-Length"])) == case.data
        case.published = True
        case.operations.append("PUT")
        self.reply(200, ETag='"revision-1"')

    def do_GET(self):
        url = urlsplit(self.path)
        if url.query:
            query = parse_qs(url.query)
            prefix = query["prefix"][0]
            case = self.server.cases[prefix.split("/")[1]]
            assert url.path == "/readback/"
            token, = query.pop("continuation-token", [""])
            assert query == {"list-type": ["2"], "delimiter": ["/"], "prefix": [prefix]}
            if self.server.delay:
                time.sleep(self.server.delay)
            return self.reply(200, case.listing(prefix, token), **{"Content-Type": "application/xml"})

        case = self.file()
        assert case.published and not case.read
        case.operations.append("GET")
        case.read = True
        data = case.data
        if case.name.startswith("tamper"):
            data = b"X" + data[1:]
        if case.name.startswith("different"):
            data += b"x"
        tag = "" if "noversion" in case.name else '"revision-1"'
        if tag:
            assert self.headers["If-Match"] == tag
        length = len(data)
        assert self.headers["Range"] == f"bytes=0-{length-1}"
        self.reply(206, data, **{"Content-Range": f"bytes 0-{length-1}/{length}", "ETag": tag})


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--skip-build", action="store_true")
    parser.add_argument("--tsan", action="store_true")
    parser.add_argument("--delay-ms", type=int, default=0, choices=range(0, 301), metavar="MS")
    args = parser.parse_args()
    if not __debug__:
        parser.error("Enable assertions")
    scenarios = ["good0", "good3", "good6", "emptygood3"]
    scenarios += ["goodpagedfirst2", "goodpagedmiddle2", "goodpagedlast2", "emptygoodpagedfirst2"]
    if not args.delay_ms:
        scenarios += ["pagedearlyloopmiddle2", "pagedlateduplicate2", "pagedlatealias2", "pagedlateloop2"]
        scenarios += ["absent3", "file3", "alias3", "moved3", "tamper3", "changed3",
                      "sibling3", "different3", "foreign3", "noversion3", "emptynoversion3",
                      "blank3", "weak3", "emptyblank3"]
    command = ["swift", "test", "--filter", "s3WriteReadback"]
    if args.tsan:
        command += ["--scratch-path", ".build/tsan-rc", "--sanitize=thread"]
    if args.skip_build:
        command.append("--skip-build")
    with Server(("127.0.0.1", 0), Service) as server:
        server.failed = False
        server.cases = {name: (Paged(name) if "paged" in name else Case(name)) for name in scenarios}
        server.delay = args.delay_ms / 1000
        worker = Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            result = subprocess.run(command, env=dict(os.environ, MOUNTLY_S3_WRITE_GATE=str(server.server_port),
                                    MOUNTLY_S3_WRITE_CASES=",".join(scenarios)), timeout=300)
        finally:
            server.shutdown()
            worker.join()
        for case in server.cases.values():
            print(case.name, case.operations, flush=True)
        assert not server.failed, "Unexpected S3 request"
        result.check_returncode()
        for case in server.cases.values():
            case.verify()
        print("PASS S3 readback", len(scenarios), "cases, exact path checks and one conditional PUT each")


if __name__ == "__main__":
    main()
