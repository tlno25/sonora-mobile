"""CI artifact checks: enforce mobile architecture, budget and integrity."""
import hashlib
import pathlib
import struct
import sys
import zipfile

kind, raw = sys.argv[1:]
path = pathlib.Path(raw)
assert kind in ("apk", "ipa"), kind
assert path.suffix == "." + kind
assert 0 < path.stat().st_size < 64 * 1024 * 1024, "Development artifact exceeds 64 MiB"
with zipfile.ZipFile(path) as archive:
    assert archive.testzip() is None, "Corrupt archive"
    names = archive.namelist()
    assert len(names) == len(set(names)), "Duplicate archive entry"
    for name in names:
        assert not name.startswith("/") and ".." not in pathlib.PurePosixPath(name).parts, name
    if kind == "apk":
        assert "AndroidManifest.xml" in names
        libraries = [name for name in names if name.startswith("lib/") and name.endswith(".so")]
        assert "lib/arm64-v8a/libsonora_mobile_core.so" in libraries
        assert libraries and all(name.startswith("lib/arm64-v8a/") for name in libraries), libraries
        for library in libraries:
            with archive.open(library) as binary:
                header = binary.read(64)
                assert header[:6] == b"\x7fELF\x02\x01", library
                assert struct.unpack_from("<H", header, 18)[0] == 183, library
    else:
        app = "Payload/SonoraMobile.app/"
        assert app + "Info.plist" in names
        assert app + "SonoraMobile" in names
        with archive.open(app + "SonoraMobile") as binary:
            header = binary.read(32)
            # Thin ARM64 Mach-O. Device platform is independently checked by vtool in CI.
            assert header[:4] == b"\xcf\xfa\xed\xfe", "Unexpected Mach-O"
            assert struct.unpack_from("<I", header, 4)[0] == 0x0100000C, "Not ARM64"
digest = hashlib.sha256()
with path.open("rb") as stream:
    for chunk in iter(lambda: stream.read(1024 * 1024), b""):
        digest.update(chunk)
path.with_suffix(path.suffix + ".sha256").write_text(f"{digest.hexdigest()}  {path.name}\n")
print(f"{path.name}: {path.stat().st_size:,} bytes, {digest.hexdigest()}")
