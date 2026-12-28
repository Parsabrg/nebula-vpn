"""Rebuilds the patched flutter_v2ray_client that the app builds against.

Run before the first build, and after any `flutter pub get` that changes the
plugin version:

    python third_party_src/vendor_plugin.py

Why the plugin is patched at all: Hysteria2 does not run on Xray-core. Xray
accepts Salamander obfuscation and silently discards it -- a client offering a
deliberately wrong password authenticates -- so a server configured for
obfuscation has none, and a client applying real Salamander cannot reach one
that does. The patch runs the reference Hysteria2 client as a child process
behind the tun2socks bridge instead. See docs/adr/0003 and 0004.

Why vendored rather than forked: the upstream plugin is unmodified apart from
the patch here, and a fork would mean carrying a 53MB `.aar` in this
repository to change a few hundred lines.

Why the native parts are fetched or built rather than committed: four ABIs at
~22MB each is 90MB. Release files are pinned by digest below, and anything that
does not match is refused; Hysteria2 and hev-socks5-tunnel are built from
pinned commits (Hysteria2 needs Go 1.26 and the Android NDK).
"""

import hashlib
import io
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request
import zipfile
from pathlib import Path

PLUGIN = "flutter_v2ray_client"
VERSION = "3.4.1"
# Hysteria2, built here from a pinned commit of its 2.14.1 release with the
# Android NDK for API 26, the app's minimum. The release's own Android
# binaries are built for API 29: on Android 8 and 9 they fail to start
# ("cannot locate symbol android_get_device_api_level"), so every Hysteria2
# connect there failed. The flags are the release's own (hyperbole.py).
HYSTERIA_REPO = "https://github.com/apernet/hysteria"
HYSTERIA_TAG = "app/v2.14.1"
HYSTERIA_COMMIT = "9e099131c474a699d2c310bab676d0d717c497f0"
HYSTERIA_GO = (1, 26)
ANDROID_API = 26

# Per ABI: Go's GOARCH (and GOARM), the NDK compiler's target, the app's arch name.
ANDROID_ABIS = {
    "arm64-v8a": ({"GOARCH": "arm64"}, "aarch64-linux-android", "arm64"),
    "armeabi-v7a": ({"GOARCH": "arm", "GOARM": "7"}, "armv7a-linux-androideabi", "armv7"),
    "x86_64": ({"GOARCH": "amd64"}, "x86_64-linux-android", "amd64"),
    "x86": ({"GOARCH": "386"}, "i686-linux-android", "386"),
}

# The Xray engine itself. The plugin ships one (26.6.1 with 3.4.1); this is
# the release the desktop runtimes pin, for its newer TLS options (the fragment
# lists, Encrypted Client Hello lookups), plus the decoy hello (sockopt
# dialMode "Decoy222"): 2dust's AndroidLibXrayLite v26.11.9 built unchanged
# from Parsabrg/AndroidLibXrayLite, with xray-core replaced by
# Parsabrg/Xray-core v26.11.9-nebula.4 (v26.11.9 plus that one feature, and a
# fix for a crash on 32-bit ARM when a WireGuard outbound is created).
XRAY_AAR = (
    "https://github.com/Parsabrg/AndroidLibXrayLite/releases/download/v26.11.9-nebula.4/libv2ray.aar",
    "a6cff3eb3607758d1d6ffb0be9827991f059ba3072b4eb45d1459b77692a1732",
)

# hev-socks5-tunnel, the bridge from the VPN interface to the engine's local
# proxy, in place of the badvpn tun2socks the plugin ships: after hours of use
# that one left the tunnel reading "connected" while carrying nothing, and
# v2rayNG had already moved to hev. There is no released Android library, and
# the JNI class name is compiled in, so it is built here from a pinned commit
# (its submodules are pinned by that commit) with the Android NDK.
HEV_REPO = "https://github.com/heiher/hev-socks5-tunnel"
HEV_TAG = "2.21.0"
HEV_COMMIT = "74a76b9eca60f34b72f333f8664d353a0c9adf20"
HEV_JNI_CLASS = ("dev/amirzr/flutter_v2ray_client/v2ray/services", "TProxyService")

# CottenDNS, the DNS tunnel's client (plan 10): one release zip carries all
# four ABIs as executables named like libraries, run as a child process the
# same way as Hysteria2. Pinned to the release the server half uses.
COTTENDNS_ZIP = (
    "https://github.com/WhiteDNS/CottenDNS/releases/download/v2026.11.04.181141-ac8e86e/"
    "CottenDNS-Android-v2026.11.04.181141-ac8e86e.zip",
    "60d23ef9f909d37c3f46d7a88035a7f2065cc02ab63bb9bf3ff943e8afdf043e",
)

# StormDNS (MIT) and Soar (Apache-2.0, through Nebula's own build in
# services/soar-bridge), the DNS tunnel's other engines: executables named
# like libraries, run as child processes like CottenDNS. StormDNS's Termux
# builds are Android executables; for x86 its static Linux ones. Pinned to the
# releases the server half uses (install.sh).
STORMDNS_RELEASE = (
    "https://github.com/NullRoute1970/StormDNS/releases/download/v2026.05.13.223445-87348df/"
)
STORMDNS_VERSION = "v2026.05.13.223445-87348df"
STORMDNS_ARCHIVES = {
    "arm64-v8a": (
        "StormDNS_Client_Termux_ARM64",
        "b26b5559815756f70b1e9ec07791761447d37a05a25023e013b78405aaad51c9",
    ),
    "armeabi-v7a": (
        "StormDNS_Client_Termux_ARMV7",
        "f95c1d96a97f464cfbb9c71bef99dcfcfa906c503baea0978f158085a0b31ca0",
    ),
    "x86_64": (
        "StormDNS_Client_Linux_AMD64",
        "072dc2d5b11e8f83af19edc77541cc641228dfdd374a449cb9f41ab31e764e81",
    ),
    "x86": (
        "StormDNS_Client_Linux_X86",
        "2945f2ed03ce17d38a1c5759aa1f2d1ea4399401e7cb21d91e14d3d4a75613e9",
    ),
}
SOAR_RELEASE = "https://github.com/Parsabrg/nebula-vpn/releases/download/soar-bridge-v0.2.9/"
SOAR_BINARIES = {
    "arm64-v8a": (
        "nebula-soar-linux-arm64",
        "1fb0ae2dbeed46940af7cf22b8da39b1875a60c49aa40edab1e4f4ad6be76f26",
    ),
    "armeabi-v7a": (
        "nebula-soar-linux-armv7",
        "3a44d3021cdb43260d7c4eb02fa433db86663f11227ae6aeab9f72b446dd267e",
    ),
    "x86_64": (
        "nebula-soar-linux-amd64",
        "5787e71cf49925f765f3437c23e0913656703813e05fe8279732718db5db62d8",
    ),
    "x86": (
        "nebula-soar-linux-386",
        "68c43d956c52ff2cc1d69f9472938c1789a25a11f5f920ca5c78a16ca0d11868",
    ),
}

# Aether, the Cloudflare WARP client (patterniha/Aether, AGPL-3.0), built from
# Parsabrg/Aether: 2.5.4 plus --socks-auth (patterniha/Aether#1), so the
# local proxy takes only Nebula. WARP mode
# and the way in to our servers through WARP. Run as a child process like
# Hysteria2; the `aether` binary of each release archive is taken, and its
# Psiphon for "Leave outside Iran" (the archives also carry Tor's, unused). No x86
# build is published, so 32-bit emulators have no WARP.
AETHER_RELEASE = "https://github.com/Parsabrg/Aether/releases/download/v2.5.4-nebula.2/"
AETHER_ARCHIVES = {
    "arm64-v8a": (
        "aether-android-arm64.tar.gz",
        "85abdc9206c342429ba83ad17d9cd0daacdedf57e69bb3ef371cf67db953192e",
    ),
    "armeabi-v7a": (
        "aether-android-armv7.tar.gz",
        "0527d297f897a459d5d126a5c9ff24feda93f1fbd6d0f94e3b1b48e17cdace7d",
    ),
    "x86_64": (
        "aether-android-x86_64.tar.gz",
        "0ad690cf5b304cbe37c3819850b0309bcc8236d13ea67f9e987181a628e15ae8",
    ),
}

HERE = Path(__file__).resolve().parent
MOBILE = HERE.parent
TARGET = MOBILE / "third_party" / PLUGIN
PATCH = HERE / f"{PLUGIN}-{VERSION}.patch"
HEV_PATCH = HERE / f"hev-socks5-tunnel-{HEV_TAG}.patch"


def patch_digest() -> str:
    """SHA-256 of the patches and of this script, line endings normalised as git
    stores them. This script holds every engine pin: a copy vendored before a
    pin moved built fine with the old engine (stock Xray, without the decoy)."""
    digest = hashlib.sha256()
    for source in (PATCH, HEV_PATCH, Path(__file__)):
        digest.update(source.read_bytes().replace(b"\r\n", b"\n"))
    return digest.hexdigest()


def download(url: str) -> bytes:
    """The file at [url], or its copy in NEBULA_VENDOR_CACHE (a folder of
    files named as the URL ends) when one is there. For networks where large
    GitHub downloads keep being reset: fetch them once by other means, such
    as `gh release download`. The digest checks after this apply either way.
    """
    cache = os.environ.get("NEBULA_VENDOR_CACHE")
    if cache:
        copy = Path(cache) / url.rsplit("/", 1)[-1]
        if copy.is_file():
            print(f"  using {copy}")
            return copy.read_bytes()
    with urllib.request.urlopen(url, timeout=600) as response:  # noqa: S310
        return response.read()


def pub_cache_source() -> Path:
    for root in (
        Path(os.environ.get("PUB_CACHE") or Path.home() / ".pub-cache"),
        Path.home() / "AppData" / "Local" / "Pub" / "Cache",
    ):
        candidate = root / "hosted" / "pub.dev" / f"{PLUGIN}-{VERSION}"
        if candidate.is_dir():
            return candidate
    raise SystemExit(
        f"{PLUGIN}-{VERSION} not in the pub cache. Run `flutter pub get` first."
    )


def fetch_engine(into: Path) -> None:
    url, digest = XRAY_AAR
    print(f"  downloading {url.rsplit('/', 3)[-2]} libv2ray.aar")
    payload = download(url)
    actual = hashlib.sha256(payload).hexdigest()
    if actual != digest:
        raise SystemExit(
            f"libv2ray.aar digest mismatch\n  expected {digest}\n  got      {actual}"
        )
    into.write_bytes(payload)


def fetch_cottendns(jni_libs: Path) -> None:
    url, digest = COTTENDNS_ZIP
    print(f"  downloading {url.rsplit('/', 1)[-1]}")
    payload = download(url)
    actual = hashlib.sha256(payload).hexdigest()
    if actual != digest:
        raise SystemExit(
            f"CottenDNS zip digest mismatch\n  expected {digest}\n  got      {actual}"
        )
    with zipfile.ZipFile(io.BytesIO(payload)) as archive:
        for abi in ANDROID_ABIS:
            name = f"jniLibs/{abi}/libcottendns_client.so"
            (jni_libs / abi / "libcottendns_client.so").write_bytes(archive.read(name))
            print(f"  {abi:<12} extracted")


def _verified(url: str, digest: str) -> bytes:
    print(f"  downloading {url.rsplit('/', 1)[-1]}")
    payload = download(url)
    actual = hashlib.sha256(payload).hexdigest()
    if actual != digest:
        raise SystemExit(f"{url} digest mismatch\n  expected {digest}\n  got      {actual}")
    return payload


def fetch_dns_engines(jni_libs: Path) -> None:
    for abi, (name, digest) in STORMDNS_ARCHIVES.items():
        payload = _verified(f"{STORMDNS_RELEASE}{name}.tar.gz", digest)
        with tarfile.open(fileobj=io.BytesIO(payload)) as archive:
            member = archive.extractfile(f"{name}_{STORMDNS_VERSION}")
            assert member is not None
            (jni_libs / abi / "libstormdns_client.so").write_bytes(member.read())
        print(f"  {abi:<12} StormDNS extracted")
    for abi, (name, digest) in SOAR_BINARIES.items():
        (jni_libs / abi / "libnebula_soar.so").write_bytes(
            _verified(f"{SOAR_RELEASE}{name}", digest)
        )
        print(f"  {abi:<12} Soar written")


def fetch_aether(jni_libs: Path) -> None:
    for abi, (archive_name, digest) in AETHER_ARCHIVES.items():
        destination = jni_libs / abi / "libaether.so"
        print(f"  {abi:<12} downloading {archive_name}")
        payload = download(AETHER_RELEASE + archive_name)
        actual = hashlib.sha256(payload).hexdigest()
        if actual != digest:
            raise SystemExit(
                f"{archive_name} digest mismatch\n  expected {digest}\n  got      {actual}"
            )
        # Psiphon too: "Leave outside Iran" runs WARP mode out through it.
        with tarfile.open(fileobj=io.BytesIO(payload), mode="r:gz") as archive:
            for member_name, library in (
                ("aether", "libaether.so"),
                ("pt/psiphon-tunnel-core", "libpsiphon.so"),
            ):
                extracted = archive.extractfile(archive.getmember(member_name))
                if extracted is None:
                    raise SystemExit(f"{archive_name} has no {member_name}")
                destination.parent.mkdir(parents=True, exist_ok=True)
                (destination.parent / library).write_bytes(extracted.read())


def android_ndk() -> Path:
    """The NDK: ANDROID_NDK_HOME, else the newest under the Android SDK."""
    if os.environ.get("ANDROID_NDK_HOME"):
        return Path(os.environ["ANDROID_NDK_HOME"])
    sdk = os.environ.get("ANDROID_HOME") or os.environ.get("ANDROID_SDK_ROOT")
    properties = MOBILE / "android" / "local.properties"
    if not sdk and properties.is_file():
        for line in properties.read_text(encoding="utf-8").splitlines():
            if line.startswith("sdk.dir="):
                # A properties file escapes ':' and '\'.
                sdk = line.split("=", 1)[1].replace(r"\:", ":").replace("\\\\", "\\")
    root = Path(sdk) / "ndk" if sdk else None
    versions = sorted(
        (path for path in root.iterdir() if path.is_dir()),
        key=lambda path: [int(part) for part in path.name.split(".") if part.isdigit()],
    ) if root and root.is_dir() else []
    if not versions:
        raise SystemExit("Android NDK not found: install one with the SDK manager or set ANDROID_NDK_HOME.")
    return versions[-1]


def build_hev(jni_libs: Path) -> None:
    ndk_build = android_ndk() / ("ndk-build.cmd" if os.name == "nt" else "ndk-build")
    package, cls = HEV_JNI_CLASS
    with tempfile.TemporaryDirectory() as work:
        source = Path(work) / "hev"
        subprocess.run(
            ["git", "-c", "advice.detachedHead=false", "clone", "--quiet", "--depth", "1", "--branch", HEV_TAG,
             "--recursive", "--shallow-submodules", HEV_REPO, str(source)],
            check=True,
        )
        head = subprocess.run(
            ["git", "rev-parse", "HEAD"], cwd=source, check=True,
            capture_output=True, text=True,
        ).stdout.strip()
        if head != HEV_COMMIT:
            raise SystemExit(f"hev-socks5-tunnel {HEV_TAG} is {head}, expected {HEV_COMMIT}")
        # Refuses connections of apps that are left out of the VPN.
        subprocess.run(["git", "apply", str(HEV_PATCH)], cwd=source, check=True)
        subprocess.run(
            [str(ndk_build), "NDK_PROJECT_PATH=.", "APP_BUILD_SCRIPT=Android.mk",
             "NDK_APPLICATION_MK=Application.mk", "APP_PLATFORM=android-26",
             f"APP_CFLAGS=-O3 -DPKGNAME={package} -DCLSNAME={cls}", "-j8"],
            cwd=source, check=True, capture_output=True,
        )
        for abi in ANDROID_ABIS:
            built = source / "libs" / abi / "libhev-socks5-tunnel.so"
            shutil.copyfile(built, jni_libs / abi / "libhev-socks5-tunnel.so")
            # badvpn's tun2socks, which hev replaces.
            (jni_libs / abi / "libtun2socks.so").unlink(missing_ok=True)
            print(f"  {abi:<12} built")


def build_hysteria(jni_libs: Path) -> None:
    """Builds libhysteria.so for each ABI from the pinned commit (see above)."""
    go = shutil.which("go")
    if go is None:
        raise SystemExit(f"Go {HYSTERIA_GO[0]}.{HYSTERIA_GO[1]} or newer is needed to build Hysteria2.")
    version = subprocess.run(
        [go, "env", "GOVERSION"], check=True, capture_output=True, text=True,
    ).stdout.strip()
    numbers = tuple(int(part) for part in version.removeprefix("go").split(".")[:2])
    if numbers < HYSTERIA_GO:
        raise SystemExit(
            f"Hysteria2 needs Go {HYSTERIA_GO[0]}.{HYSTERIA_GO[1]} or newer, found {version}."
        )
    if os.name == "nt":
        host = "windows-x86_64"
    else:
        host = "darwin-x86_64" if sys.platform == "darwin" else "linux-x86_64"
    compilers = android_ndk() / "toolchains" / "llvm" / "prebuilt" / host / "bin"
    suffix = ".cmd" if os.name == "nt" else ""
    package = "github.com/apernet/hysteria/app/v2/cmd"
    with tempfile.TemporaryDirectory() as work:
        source = Path(work) / "hysteria"
        subprocess.run(
            ["git", "-c", "advice.detachedHead=false", "clone", "--quiet", "--depth", "1",
             "--branch", HYSTERIA_TAG, HYSTERIA_REPO, str(source)],
            check=True,
        )
        head = subprocess.run(
            ["git", "rev-parse", "HEAD"], cwd=source, check=True,
            capture_output=True, text=True,
        ).stdout.strip()
        if head != HYSTERIA_COMMIT:
            raise SystemExit(f"Hysteria2 {HYSTERIA_TAG} is {head}, expected {HYSTERIA_COMMIT}")
        for abi, (goarch, target, arch) in ANDROID_ABIS.items():
            out = jni_libs / abi / "libhysteria.so"
            out.parent.mkdir(parents=True, exist_ok=True)
            env = {
                **os.environ, **goarch, "GOOS": "android", "CGO_ENABLED": "1",
                "CC": str(compilers / f"{target}{ANDROID_API}-clang{suffix}"),
            }
            ldflags = " ".join([
                "-s", "-w", "-buildid=",
                # As the release: github.com/wlynxg/anet reaches into package net.
                "-checklinkname=0",
                f"-X {package}.appVersion={HYSTERIA_TAG.split('/')[-1]}",
                f"-X {package}.appType=release",
                f"-X {package}.appCommit={HYSTERIA_COMMIT}",
                f"-X {package}.appPlatform=android",
                f"-X {package}.appArch={arch}",
            ])
            subprocess.run(
                [go, "build", "-trimpath", "-ldflags", ldflags, "-o", str(out), "./app"],
                cwd=source, env=env, check=True,
            )
            print(f"  {abi:<12} built")


def stamp() -> None:
    """Which patch this copy was made from: the Android build compares it with
    the patch in the tree and refuses a stale copy (one from before the Aether
    hunks built fine and lacked them). Written last: a run cut short left a
    stamped copy without its engines, and an app that crashed on connecting."""

    (TARGET / ".patch-sha256").write_text(patch_digest() + "\n", encoding="ascii")


def main() -> None:
    source = pub_cache_source()
    print(f"vendoring {source.name}")
    if TARGET.exists():
        shutil.rmtree(TARGET, ignore_errors=True)
    TARGET.parent.mkdir(parents=True, exist_ok=True)
    shutil.copytree(source, TARGET)
    # The pub cache is read-only; the copy has to be writable to patch.
    for path in TARGET.rglob("*"):
        if path.is_file():
            path.chmod(0o644)

    print("applying patch")
    # GIT_CEILING_DIRECTORIES stops git discovering this repository around
    # the copy. Inside a work tree, `git apply` resolves the patch's paths
    # against the repository root, finds none of them, reports each as
    # "Skipped patch" and exits 0 -- leaving an unpatched plugin that builds
    # fine and whose Hysteria2 profile carries nothing.
    environment = {**os.environ, "GIT_CEILING_DIRECTORIES": str(TARGET.parent.parent)}
    result = subprocess.run(
        ["git", "apply", "--verbose", "--unsafe-paths", f"--directory={TARGET.name}", str(PATCH)],
        cwd=TARGET.parent,
        capture_output=True,
        text=True,
        env=environment,
    )
    if result.returncode != 0 or "Skipped patch" in result.stderr:
        raise SystemExit(f"patch failed:\n{result.stderr}")
    # Apple builds need the patched Dart side only; the Android engines
    # below need the NDK, which macOS runners do not carry.
    if "--source-only" in sys.argv[1:]:
        stamp()
        print("done (source only: no Android engines).")
        return

    print(f"building Hysteria2 {HYSTERIA_TAG} for API {ANDROID_API} (pinned by commit)")
    build_hysteria(TARGET / "android/src/main/jniLibs")

    print(f"building hev-socks5-tunnel {HEV_TAG} (pinned by commit)")
    build_hev(TARGET / "android/src/main/jniLibs")

    print("fetching the Xray engine (pinned by digest)")
    fetch_engine(TARGET / "android/libs/libv2ray.aar")

    print("fetching the CottenDNS client (pinned by digest)")
    fetch_cottendns(TARGET / "android/src/main/jniLibs")

    print("fetching the StormDNS and Soar clients (pinned by digest)")
    fetch_dns_engines(TARGET / "android/src/main/jniLibs")

    print("fetching the Aether WARP client (pinned by digest)")
    fetch_aether(TARGET / "android/src/main/jniLibs")

    # Xray's routing data in the plugin's AAR, cut to what the app names
    # (tool/trim_geodata.py): 27 MB of every country and category, otherwise.
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "tool"))
    import trim_geodata

    trim_geodata.trim_path(TARGET / "android/libs/libv2ray.aar")
    stamp()

    print()
    print("done. `flutter build apk` will now use the patched plugin via")
    print("pubspec_overrides.yaml.")


if __name__ == "__main__":
    sys.exit(main())
