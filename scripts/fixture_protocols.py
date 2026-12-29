"""Names and wire order must match fixtureProviders in the Swift tests."""

IMPLICIT_FTPS = "FTPS-Implicit"
DIRECT = ("SFTP", "FTP", "WebDAV", "S3", "FTPS", IMPLICIT_FTPS)
FILES = tuple(name for name in DIRECT if name != "S3")
RENAME = tuple(name for name in FILES if name != "WebDAV")
