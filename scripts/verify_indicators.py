"""Verify the packaged Finder Sync extension without registering or enabling it."""

from pathlib import Path
import plistlib
import subprocess
import sys

app = Path(sys.argv[1])
host = plistlib.loads((app / "Contents/Info.plist").read_bytes())
plugin = app / "Contents/PlugIns/MountlyFinder.appex"
info = plistlib.loads((plugin / "Contents/Info.plist").read_bytes())
binary = plugin / "Contents/MacOS" / info["CFBundleExecutable"]

for key in ("CFBundleVersion", "CFBundleShortVersionString", "LSMinimumSystemVersion"):
    assert info[key] == host[key], key
assert info["CFBundlePackageType"] == "XPC!"
assert info["CFBundleIdentifier"] == host["CFBundleIdentifier"] + ".Finder"
assert info["NSExtension"]["NSExtensionPointIdentifier"] == "com.apple.FinderSync"
principal = info["NSExtension"]["NSExtensionPrincipalClass"]

subprocess.run(["codesign", "--verify", "--strict", plugin], check=True)
permissions = subprocess.check_output(["codesign", "-d", "--entitlements", "-", "--xml", plugin])
assert plistlib.loads(permissions) == {"com.apple.security.app-sandbox": True}
linked = subprocess.check_output(["otool", "-L", binary], text=True)
assert "FinderSync.framework" in linked and "libcurl" not in linked
symbols = subprocess.check_output(["nm", binary], text=True)
assert "_OBJC_CLASS_$_" + principal in symbols
assert "_NSExtensionMain" in symbols
print("PASS Finder Sync bundle, sandbox-only permissions, principal class and host version")
