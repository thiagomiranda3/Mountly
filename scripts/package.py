"""Build a relocatable app. FSKit needs two provisioning profiles from the same team."""

from pathlib import Path
from subprocess import check_output, check_call
import mmap, os, sys, shutil, plistlib

root = Path("dist/.build.noindex/Mountly.app")
if root.exists():
    shutil.rmtree(root)
env = os.environ
signer = env.get("SIGN_IDENTITY", "-")
team = env.get("TEAM_ID")
fskit = bool(env.get("EXT_PROFILE"))
if fskit and not (team and env.get("APP_PROFILE") and signer != "-"):
    sys.exit("Set SIGN_IDENTITY, TEAM_ID, APP_PROFILE, EXT_PROFILE")
base = "io.github.thiagomiranda3.Mountly"
bin = Path(sys.argv[1])
contents = root / "Contents"
libs = contents / "Frameworks"
licenses = contents / "Resources/Licenses"
for folder in [libs, licenses]:
    folder.mkdir(parents=True, exist_ok=True)
shutil.copy("LICENSE", licenses / "Mountly.txt")
shutil.copy(".build/Mountly.icns", contents / "Resources" / "Mountly.icns")


def bundle(binary, ext=False, origin=None):
    # Resolve absolute Homebrew install names and replace them with bundle-relative names.
    deps = check_output(["otool", "-L", binary], text=True).splitlines()[1:]
    changes = []
    library = binary.suffix == ".dylib"
    if library:
        changes += ["-id", "@rpath/" + binary.name]
        deps = deps[1:]
    for line in deps:
        src = Path(line.strip().split(" (compatibility")[0])
        old = str(src)
        if old.startswith("@rpath/") and origin:
            src = origin.parent / src.name
        if not str(src).startswith(env["HOMEBREW_PREFIX"] + "/"):
            continue
        dest = libs / src.name
        if not dest.exists():
            shutil.copy(src, dest)
            dest.chmod(0o755)
            folder = src.parent.parent
            notices = [
                n
                for n in folder.iterdir()
                if n.name.upper().startswith(("LICENSE", "COPYING", "NOTICE"))
                and n.is_file()
            ]
            if not notices:
                sys.exit("Missing license for " + str(src))
            for n in notices:
                shutil.copy(n, licenses / (folder.name + "-" + n.name))
            bundle(dest, origin=src)
        rel = os.path.relpath(dest, binary.parent)
        changes += ["-change", old, "@loader_path/" + rel]
    if changes:
        check_call(["install_name_tool", *changes, binary])


def sign(path, entitlements=None):
    args = ["codesign", "--force", "--sign", signer]
    if signer != "-":
        args += ["--timestamp", "--options", "runtime"]
    if entitlements:
        args += ["--entitlements", entitlements]
    check_call(args + [path])


def copy_executable(exe):
    # Keep the dSYMs and original binaries in the build folder. Only strip
    # the debug map (which embeds absolute source paths) in the shipped copy.
    shutil.copy(bin / exe.name, exe)
    check_call(["xcrun", "strip", "-S", exe])


def create(target, executable, ext):
    folder = target / "Contents"
    exe = folder / "MacOS" / executable
    exe.parent.mkdir(parents=True, exist_ok=True)
    copy_executable(exe)
    bundle(exe, ext)
    ident = base + (".FileSystem" if ext else "")
    info = dict(
        CFBundleDevelopmentRegion="pt-BR",
        CFBundleDisplayName="Mountly",
        CFBundleName=executable,
        CFBundleIdentifier=ident,
        CFBundleExecutable=executable,
        CFBundleShortVersionString="1.0.0",
        CFBundleInfoDictionaryVersion="6.0",
        CFBundleVersion="247",
        MountlyChannel="rc.23",
        LSMinimumSystemVersion="27.0",
        CFBundlePackageType="XPC!" if ext else "APPL",
        CFBundleSupportedPlatforms=["MacOSX"],
    )
    if ext:
        info["EXAppExtensionAttributes"] = dict(
            EXExtensionPointIdentifier="com.apple.fskit.fsmodule",
            FSShortName="mountly",
            FSSupportsBlockResources=False,
            FSSupportsServerURLs=True,
            FSSupportedSchemes=["mountly"],
            FSVolumeAlwaysIgnoreOwnership=True,
            FSPersonalities={"Mountly": {"FSName": "Mountly", "FSMountArguments": ""}},
        )
    else:
        info.update(
            LSUIElement=True,
            CFBundleURLTypes=[dict(
                CFBundleTypeRole="Editor",
                CFBundleURLName=base + ".OneDrive",
                CFBundleURLSchemes=["msauth." + base],
            )],
            NSServices=[dict(
                NSMenuItem={"default": "Mountly Actions…"},
                NSMessage="mountlySelection",
                NSPortName=executable,
                NSSendTypes=["public.file-url"],
                NSSendFileTypes=["public.item"],
                NSRequiredContext={"NSApplicationIdentifier": "com.apple.finder"},
            )],
            NSLocationUsageDescription="Identificar a rede Wi-Fi para montar seus volumes automaticamente.",
            NSLocationWhenInUseUsageDescription="Identificar a rede Wi-Fi para montar seus volumes automaticamente.",
            CFBundleIconFile="Mountly.icns",
            NSHighResolutionCapable=True,
            NSPrincipalClass="NSApplication",
        )
    for locale in Path("Resources").glob("*.lproj"):
        shutil.copytree(locale, folder / "Resources" / locale.name, dirs_exist_ok=True)
    ent = None
    if fskit:
        group = team + "." + base
        info["MountlyKeychainGroup"] = group
        permissions = {
            "com.apple.application-identifier": team + "." + ident,
            "com.apple.developer.team-identifier": team,
            "keychain-access-groups": [group],
        }
        if ext:
            permissions.update(
                {
                    "com.apple.security.app-sandbox": True,
                    "com.apple.security.network.client": True,
                    "com.apple.developer.fskit.fsmodule": True,
                }
            )
        else:
            permissions["com.apple.developer.fskit.mount"] = True
        ent = Path("dist") / (executable + ".entitlements")
        ent.write_bytes(plistlib.dumps(permissions))
        shutil.copy(
            env["EXT_PROFILE" if ext else "APP_PROFILE"],
            folder / "embedded.provisionprofile",
        )
    (folder / "Info.plist").write_bytes(plistlib.dumps(info))
    return ent


def finder_extension():
    target = contents / "PlugIns/MountlyFinder.appex"
    folder = target / "Contents"
    exe = folder / "MacOS/FinderExtension"
    exe.parent.mkdir(parents=True)
    copy_executable(exe)
    host = plistlib.loads((contents / "Info.plist").read_bytes())
    info = {key: host[key] for key in (
        "CFBundleDevelopmentRegion", "CFBundleShortVersionString",
        "CFBundleInfoDictionaryVersion", "CFBundleVersion", "LSMinimumSystemVersion",
        "CFBundleSupportedPlatforms",
    )}
    info.update(
        CFBundleDisplayName="Mountly",
        CFBundleName="MountlyFinder",
        CFBundleIdentifier=base + ".Finder",
        CFBundleExecutable=exe.name,
        CFBundlePackageType="XPC!",
        NSExtension=dict(NSExtensionPointIdentifier="com.apple.FinderSync",
                         NSExtensionPrincipalClass="MountlyFinderSync"),
    )
    (folder / "Info.plist").write_bytes(plistlib.dumps(info))
    for locale in Path("Resources").glob("*.lproj"):
        dest = folder / "Resources" / locale.name
        dest.mkdir(parents=True)
        shutil.copy(locale / "Localizable.strings", dest)
    ent = Path("dist/FinderExtension.entitlements")
    ent.write_bytes(plistlib.dumps({"com.apple.security.app-sandbox": True}))
    sign(target, ent)


main_ent = create(root, "Mountly", False)
check_call(["scripts/shortcuts.sh", str(bin.resolve()), str((contents / "Resources").resolve())])
if fskit:
    ext = contents / "Extensions/MountlyFS.appex"
    ext_ent = create(ext, "VolumeExtension", True)
for lib in libs.iterdir():
    sign(lib)
if fskit:
    sign(ext, ext_ent)
finder_extension()
if env.get("MOUNTLY_RCLONE_ARCHIVE"):
    from rclone_bundle import prepare
    sign(prepare(env["MOUNTLY_RCLONE_ARCHIVE"], contents))
sign(root, main_ent)

# Check the final bundle, including nested executables, resources and libraries.
prefixes = {os.fsencode(path) + b"/" for path in (Path.cwd(), bin.resolve(), Path.home())
            if path.is_absolute() and path.parent != path}
for file in root.rglob("*"):
    if file.is_file() and file.stat().st_size:
        with file.open("rb") as stream, mmap.mmap(stream.fileno(), 0, access=mmap.ACCESS_READ) as data:
            if any(data.find(prefix) != -1 for prefix in prefixes):
                sys.exit("Local build path in " + str(file.relative_to(root)))
