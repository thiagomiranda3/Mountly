"""Names and wire order must match fixtureProviders in the Swift tests."""

IMPLICIT_FTPS = "FTPS-Implicit"
DIRECT = ("SFTP", "FTP", "WebDAV", "S3", "FTPS", IMPLICIT_FTPS)
FILES = tuple(name for name in DIRECT if name != "S3")
RENAME = tuple(name for name in FILES if name != "WebDAV")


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
