"""Names and wire order must match fixtureProviders in the Swift tests."""

IMPLICIT_FTPS = "FTPS-Implicit"
DIRECT = ("SFTP", "FTP", "WebDAV", "S3", "FTPS", IMPLICIT_FTPS)
FILES = tuple(name for name in DIRECT if name != "S3")
RENAME = tuple(name for name in FILES if name != "WebDAV")


def read_propfind(handler, *, type_only=False, lock=False):
    """Consume the XML before reusing HTTP/1.1 and require one metadata projection."""
    from xml.etree import ElementTree

    assert handler.command == "PROPFIND"
    assert not handler.headers.get("Transfer-Encoding")
    assert handler.headers.get_content_type() == "application/xml"
    assert handler.headers.get_all("Depth") in (["0"], ["1"])
    lengths = handler.headers.get_all("Content-Length")
    assert lengths and len(lengths) == 1
    size = int(lengths[0])
    assert 0 < size <= 256
    root = ElementTree.fromstring(handler.rfile.read(size))
    assert root.tag == "{DAV:}propfind" and len(root) == 1
    prop = root[0]
    assert prop.tag == "{DAV:}prop" and all(not len(child) for child in prop)
    expected = ["resourcetype"]
    if type_only:
        assert handler.headers["Depth"] == "0"
    else:
        expected += ["getcontentlength", "getlastmodified", "getetag"]
    if lock:
        assert not type_only and handler.headers["Depth"] == "0"
        expected.append("lockdiscovery")
    actual = sorted(child.tag for child in prop)
    assert actual == sorted("{DAV:}" + field for field in expected), (
        handler.path.split("?", 1)[0], handler.headers["Depth"], actual, expected
    )


def quoted_validators(app, environ, respond):
    import re

    # Present quoted validators as a strong-ETag DAV server would.
    response = []

    def collect(status, headers, exc_info=None):
        response[:] = [status, headers]

    result = app(environ, collect)
    try:
        body = b"".join(result)
    finally:
        if hasattr(result, "close"):
            result.close()
    body = re.sub(rb'(<[\w:]*getetag>)([^<"]+)(</[\w:]*getetag>)', rb'\1"\2"\3', body)
    status, headers = response
    headers = [(k, v) for k, v in headers if k.lower() != "content-length"]
    respond(status, headers + [("Content-Length", str(len(body)))])
    return [body]
