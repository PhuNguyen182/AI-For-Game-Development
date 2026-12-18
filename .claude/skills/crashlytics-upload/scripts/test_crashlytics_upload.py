"""Tests for crashlytics_upload.py. Run: python3 -I .claude/skills/crashlytics-upload/scripts/test_crashlytics_upload.py

Synthetic fixtures and a fake process runner: nothing here starts Java, aapt2 or firebase, and nothing opens a socket.
"""
import io
import json
import os
import plistlib
import shutil
import struct
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import crashlytics_upload as cu  # noqa: E402

PKG = "com.example.game"
APP = "1:1234567890:android:abc123def456"
IOS_APP = "1:1234567890:ios:fed654cba321"
AAB_ID = "e681757d-3a35-406a-a04a-f7e0ab5c865e"
APK_ID = "8122ff86-8e0f-4e82-ac0b-5f204bb48e2e"
MAP_A = "a" * 64
MAP_B = "b" * 64
OLD_NAME = "com.crashlytics.android.build_id"
NEW_NAME = "com.google.firebase.crashlytics.mapping_file_id"
# Planted in every app config next to the app id: the script must print the id and nothing else from the file.
UNPRINTED = "value-that-must-not-be-printed"


def mapping_text(pg_id, body="com.example.Foo -> a.a:\n"):
    head = "# compiler: R8\n# compiler_version: 9.0.32\n"
    if pg_id:
        head += "# pg_map_id: %s\n# pg_map_hash: SHA-256 %s\n" % (pg_id, pg_id)
    return (head + body).encode()


def elf(build_id, bits=64):
    """A minimal little-endian ELF whose only program header is a PT_NOTE with a GNU build id."""
    desc = bytes.fromhex(build_id)
    note = struct.pack("<III", 4, len(desc), 3) + b"GNU\0" + desc
    ident = b"\x7fELF" + bytes([2 if bits == 64 else 1, 1, 1]) + b"\0" * 9
    if bits == 64:
        head = bytearray(ident + b"\0" * 48)
        struct.pack_into("<Q", head, 32, 64)
        struct.pack_into("<HH", head, 54, 56, 1)
        ph = bytearray(56)
        struct.pack_into("<I", ph, 0, 4)
        struct.pack_into("<Q", ph, 8, 120)
        struct.pack_into("<Q", ph, 32, len(note))
    else:
        head = bytearray(ident + b"\0" * 48)
        struct.pack_into("<I", head, 28, 64)
        struct.pack_into("<HH", head, 42, 32, 1)
        ph = bytearray(32)
        struct.pack_into("<I", ph, 0, 4)
        struct.pack_into("<I", ph, 4, 96)
        struct.pack_into("<I", ph, 16, len(note))
    return bytes(head + ph) + note


ID64 = "11" * 20
ID32 = "22" * 20
OTHER64 = "33" * 20
OTHER32 = "44" * 20
LIBS = {"arm64-v8a": elf(ID64), "armeabi-v7a": elf(ID32, bits=32)}
OTHER_LIBS = {"arm64-v8a": elf(OTHER64), "armeabi-v7a": elf(OTHER32, bits=32)}


class FakeSystem(cu.System):
    """Answers for java, bundletool, aapt2 and firebase. Build facts are registered per file name."""

    def __init__(self, root):
        self.root = root
        tools = root / "tools"
        tools.mkdir()
        self.java_path = self._touch(tools / "jdk" / "bin" / "java.exe")
        self.bundletool_path = self._touch(tools / "bundletool-all-1.17.2.jar")
        self.aapt2_path = self._touch(tools / "aapt2.exe")
        super().__init__(platform="win32",
                         environ={"PATH": "base-path", "BUNDLETOOL_JAR": str(self.bundletool_path)},
                         home=root / "home", out=io.StringIO())
        self.binaries = {"firebase": "C:/fake/firebase.exe", "aapt2": str(self.aapt2_path)}
        self.java_candidates_value = [str(self.java_path)]
        self.java_version = 'openjdk version "17.0.9"'
        self.builds = {}
        self.calls = []
        self.uploads = []
        self.firebase_rc = 0
        self.firebase_output = "ok"

    @staticmethod
    def _touch(path):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(b"")
        return path

    def which(self, name):
        return self.binaries.get(name)

    def java_candidates(self, project):
        return list(self.java_candidates_value)

    def android_players(self, project):
        return []

    def aapt2_candidates(self, project):
        found = self.which("aapt2")
        return [found] if found else []

    def run(self, argv, env=None, cwd=None, stream=False):
        argv = [str(a) for a in argv]
        self.calls.append(argv)
        joined = " ".join(argv)
        if argv[-1] == "-version":
            return 0, self.java_version
        if "crashlytics:" in joined:
            record = {"argv": argv, "env": dict(env or {}), "cwd": cwd, "files": {}}
            for arg in argv:
                value = arg.split("=", 1)[1] if arg.startswith("--resource-file=") else arg
                if os.path.isfile(value) and (value.endswith(".xml") or value.endswith(".txt")):
                    record["files"][Path(value).name] = Path(value).read_bytes()
            self.uploads.append(record)
            return self.firebase_rc, self.firebase_output
        if "dump" in argv and "manifest" in argv:
            facts = self._facts(argv)
            return 0, facts["package"] + "\n"
        if "dump" in argv and "resources" in argv and "-jar" in argv:
            facts = self._facts(argv)
            name = [a for a in argv if a.startswith("--resource=")][0].split("string/", 1)[1]
            value = facts["ids"].get(name)
            if value is None:
                return 0, ""
            return 0, "Package '%s':\n0x7f0f006c - string/%s\n\t(default) - [STR] \"%s\"\n" % (facts["package"], name, value)
        if "dump" in argv and "packagename" in argv:
            return 0, self.builds[Path(argv[-1]).name]["package"] + "\n"
        if "dump" in argv and "resources" in argv:
            facts = self.builds[Path(argv[-1]).name]
            lines = ["    resource 0x7f0f0001 string/app_name", '      () "Game"']
            for name, value in facts["ids"].items():
                lines += ["    resource 0x7f0f006c string/%s" % name, '      () "%s"' % value]
            lines += ["    resource 0x7f0f006d string/zzz", '      () "other"']
            return 0, "\n".join(lines)
        raise AssertionError("unexpected command: %s" % argv)

    def _facts(self, argv):
        bundle = [a for a in argv if a.startswith("--bundle=")][0].split("=", 1)[1]
        return self.builds[Path(bundle).name]


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="cu-test-")).resolve()
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.sys = FakeSystem(self.tmp)
        self.project = self.tmp / "proj"
        (self.project / "ProjectSettings").mkdir(parents=True)
        (self.project / "Assets").mkdir()
        self.folder = self.project / "Builds" / "1.1.0"
        self.folder.mkdir(parents=True)
        self.json = self.services(self.project / "Assets" / "StreamingAssets", [(APP, PKG)])

    def services(self, folder, clients):
        folder.mkdir(parents=True, exist_ok=True)
        path = folder / "google-services.json"
        path.write_text(json.dumps({"client": [
            {"client_info": {"mobilesdk_app_id": app, "android_client_info": {"package_name": pkg}},
             "unrelated": UNPRINTED} for app, pkg in clients]}), encoding="utf-8")
        return path

    def aab(self, name="Game.aab", pg=MAP_A, build_id=AAB_ID, package=PKG, embedded=True, id_name=OLD_NAME, dex=b"", libs=None):
        path = self.folder / name
        with zipfile.ZipFile(path, "w") as z:
            z.writestr("BundleConfig.pb", b"x")
            z.writestr("base/dex/classes.dex", dex)
            for abi, data in (libs or {}).items():
                z.writestr("base/lib/%s/libil2cpp.so" % abi, data)
            if embedded:
                z.writestr(cu.EMBEDDED_MAP, mapping_text(pg))
        self.sys.builds[name] = {"package": package, "ids": {id_name: build_id} if build_id else {}}
        return path

    def apk(self, name="Game.apk", dex=b"", build_id=APK_ID, package=PKG, libs=None):
        path = self.folder / name
        with zipfile.ZipFile(path, "w") as z:
            z.writestr("classes.dex", b"dex\n035\0" + dex + b"\0tail")
            z.writestr("classes2.dex", b"dex\n035\0nothing")
            for abi, data in (libs or {}).items():
                z.writestr("lib/%s/libil2cpp.so" % abi, data)
        self.sys.builds[name] = {"package": package, "ids": {OLD_NAME: build_id} if build_id else {}}
        return path

    def mapping(self, name="Game_mapping.txt", pg=MAP_A, body="com.example.Foo -> a.a:\n"):
        path = self.folder / name
        path.write_bytes(mapping_text(pg, body))
        return path

    def symbols(self, name="Game-1.1.0-v7-IL2CPP.symbols.zip", libs=None, suffix=".so", mtime=None):
        path = self.folder / name
        with zipfile.ZipFile(path, "w") as z:
            for abi, data in (libs or {"arm64-v8a": b"elf"}).items():
                z.writestr("%s/libil2cpp%s" % (abi, suffix), data)
        if mtime:
            os.utime(path, (mtime, mtime))
        return path

    def cli(self, *args):
        self.sys.out.seek(0)
        self.sys.out.truncate()
        code = cu.main([str(a) for a in args], self.sys)
        return code, self.sys.out.getvalue()

    def assertNoUpload(self):
        self.assertEqual(self.sys.uploads, [])


class Discovery(Base):
    def test_folder_with_aab_mapping_and_symbols(self):
        self.aab(), self.mapping(), self.symbols()
        code, out = self.cli(self.folder, "--dry-run")
        self.assertEqual(code, 0, out)
        self.assertIn(APP, out)
        self.assertIn(AAB_ID, out)
        self.assertIn(MAP_A, out)
        self.assertIn("crashlytics:mappingfile:upload", out)
        self.assertIn("crashlytics:symbols:upload", out)
        self.assertIn("IL2CPP.symbols.zip", out)

    def test_each_file_kind_as_input_resolves_the_same_folder(self):
        aab, mapping, symbols = self.aab(), self.mapping(), self.symbols()
        for path in (aab, mapping, symbols):
            code, out = self.cli(path, "--dry-run")
            self.assertEqual(code, 0, out)
            self.assertIn(AAB_ID, out)
            self.assertIn("IL2CPP.symbols.zip", out)

    def test_parent_of_version_folders_lists_candidates_and_stops(self):
        self.aab(), self.symbols()
        other = self.project / "Builds" / "1.0.4"
        other.mkdir()
        (other / "Old.aab").write_bytes(b"x")
        code, out = self.cli(self.project / "Builds", "--dry-run")
        self.assertEqual(code, cu.EXIT_CHOICE, out)
        self.assertIn("Game.aab", out)
        self.assertIn("Old.aab", out)

    def test_sibling_version_folder_is_not_searched(self):
        self.aab()
        other = self.project / "Builds" / "1.0.4"
        other.mkdir()
        (other / "Old.symbols.zip").write_bytes(b"x")
        code, out = self.cli(self.folder, "--dry-run")
        self.assertEqual(code, 0, out)
        self.assertNotIn("Old.symbols.zip", out)

    def test_empty_folder_is_not_found(self):
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_NOT_FOUND, out)
        self.assertIn("No symbol file or mapping file", out)
        self.assertEqual(self.sys.calls, [])

    def test_build_without_map_or_symbols_is_not_found(self):
        self.aab(embedded=False)
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_NOT_FOUND, out)
        self.assertIn("No symbol file or mapping file", out)
        self.assertNoUpload()

    def test_path_that_does_not_exist(self):
        code, out = self.cli(self.folder / "nope.aab")
        self.assertEqual(code, cu.EXIT_NOT_FOUND, out)
        self.assertIn("does not exist", out)

    def test_unsupported_file_type(self):
        path = self.folder / "readme.md"
        path.write_text("x")
        code, out = self.cli(path)
        self.assertEqual(code, cu.EXIT_NOT_FOUND, out)

    def test_two_aabs_are_ambiguous(self):
        self.aab("One.aab"), self.aab("Two.aab", pg=MAP_B)
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_CHOICE, out)
        self.assertIn("One.aab", out)
        self.assertIn("Two.aab", out)
        self.assertNoUpload()

    def test_direct_path_disambiguates_two_aabs(self):
        self.aab("One.aab"), self.aab("Two.aab", pg=MAP_B, build_id=APK_ID)
        code, out = self.cli(self.folder / "Two.aab", "--dry-run")
        self.assertEqual(code, 0, out)
        self.assertIn(MAP_B, out)

    def test_two_apks_without_aab_are_ambiguous(self):
        self.apk("One.apk"), self.apk("Two.apk"), self.mapping()
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_CHOICE, out)

    def test_two_symbol_zips_are_ambiguous(self):
        self.aab(), self.symbols(), self.symbols("Game-1.1.0-v6-IL2CPP.symbols.zip")
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_CHOICE, out)
        self.assertIn("v6", out)
        self.assertIn("v7", out)
        self.assertNoUpload()

    def test_symbols_option_resolves_two_zips(self):
        self.aab(), self.symbols()
        chosen = self.symbols("Game-1.1.0-v6-IL2CPP.symbols.zip")
        code, out = self.cli(self.folder, "--symbols", chosen)
        self.assertEqual(code, 0, out)
        self.assertEqual(self.sys.uploads[-1]["argv"][-1], str(chosen))

    def test_direct_zip_path_disambiguates_two_zips(self):
        self.aab(), self.symbols()
        chosen = self.symbols("Game-1.1.0-v6-IL2CPP.symbols.zip")
        code, out = self.cli(chosen)
        self.assertEqual(code, 0, out)
        self.assertEqual(self.sys.uploads[-1]["argv"][-1], str(chosen))

    def test_only_mapping_ignores_ambiguous_zips(self):
        self.aab(), self.symbols(), self.symbols("Game-1.1.0-v6-IL2CPP.symbols.zip")
        code, out = self.cli(self.folder, "--only", "mapping")
        self.assertEqual(code, 0, out)
        self.assertEqual(len(self.sys.uploads), 1)

    def test_only_symbols_missing_is_not_found(self):
        self.aab()
        code, out = self.cli(self.folder, "--only", "symbols")
        self.assertEqual(code, cu.EXIT_NOT_FOUND, out)
        self.assertNoUpload()

    def test_folder_of_unstripped_so(self):
        libs = self.tmp / "proj" / "libs"
        (libs / "arm64-v8a").mkdir(parents=True)
        (libs / "arm64-v8a" / "libil2cpp.so").write_bytes(b"elf")
        code, out = self.cli(libs, "--package", PKG)
        self.assertEqual(code, 0, out)
        self.assertEqual(self.sys.uploads[0]["argv"][-1], str(libs))


class PartialFinds(Base):
    def test_only_mapping_found(self):
        self.aab()
        code, out = self.cli(self.folder)
        self.assertEqual(code, 0, out)
        self.assertIn("Symbols:   not found", out)
        self.assertEqual(len(self.sys.uploads), 1)
        self.assertIn("crashlytics:mappingfile:upload", self.sys.uploads[0]["argv"])

    def test_only_symbols_found(self):
        self.symbols()
        code, out = self.cli(self.folder)
        self.assertEqual(code, 0, out)
        self.assertIn("Mapping:   not found", out)
        self.assertEqual(len(self.sys.uploads), 1)
        self.assertIn("crashlytics:symbols:upload", self.sys.uploads[0]["argv"])

    def test_loose_mapping_without_any_build_stops(self):
        self.mapping(), self.symbols()
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_CHOICE, out)
        self.assertIn("no .aab or .apk", out)
        self.assertNoUpload()

    def test_loose_mapping_without_any_build_allows_only_symbols(self):
        self.mapping(), self.symbols()
        code, out = self.cli(self.folder, "--only", "symbols")
        self.assertEqual(code, 0, out)
        self.assertEqual(len(self.sys.uploads), 1)


class Pairing(Base):
    def test_aab_wins_over_apk_and_apk_id_is_never_used(self):
        self.aab(), self.mapping(), self.apk(dex=("r8-map-id-" + MAP_A).encode())
        code, out = self.cli(self.folder)
        self.assertEqual(code, 0, out)
        xml = self.sys.uploads[0]["files"]["resource.xml"].decode()
        self.assertIn(AAB_ID.replace("-", ""), xml)
        self.assertNotIn(APK_ID.replace("-", ""), xml)
        self.assertIn("Game.apk", out)
        self.assertIn(APK_ID, out)

    def test_aab_uploads_its_embedded_map_when_the_loose_one_differs(self):
        self.aab(), self.mapping(pg=MAP_B)
        code, out = self.cli(self.folder)
        self.assertEqual(code, 0, out)
        self.assertEqual(self.sys.uploads[0]["files"]["mapping.txt"], mapping_text(MAP_A))
        self.assertIn("does NOT match", out)

    def test_direct_mapping_that_matches_no_build_stops(self):
        self.aab()
        loose = self.mapping(pg=MAP_B)
        code, out = self.cli(loose)
        self.assertEqual(code, cu.EXIT_CHOICE, out)
        self.assertIn(MAP_B, out)
        self.assertIn(MAP_A, out)
        self.assertNoUpload()

    def test_direct_mapping_mismatch_is_not_overridable(self):
        self.aab()
        loose = self.mapping(pg=MAP_B)
        code, out = self.cli(loose, "--allow-unverified-mapping")
        self.assertEqual(code, cu.EXIT_CHOICE, out)
        self.assertNoUpload()

    def test_direct_mapping_picks_the_aab_it_belongs_to(self):
        self.aab("One.aab", pg=MAP_B, build_id=APK_ID), self.aab("Two.aab")
        loose = self.mapping()
        code, out = self.cli(loose)
        self.assertEqual(code, 0, out)
        self.assertIn(AAB_ID.replace("-", ""), self.sys.uploads[0]["files"]["resource.xml"].decode())

    def test_direct_mapping_matching_two_aabs_stops(self):
        self.aab("One.aab", build_id=APK_ID), self.aab("Two.aab")
        loose = self.mapping()
        code, out = self.cli(loose)
        self.assertEqual(code, cu.EXIT_CHOICE, out)
        self.assertIn("One.aab", out)
        self.assertIn("Two.aab", out)

    def test_direct_mapping_without_pg_id_compares_content(self):
        path = self.folder / "Game.aab"
        with zipfile.ZipFile(path, "w") as z:
            z.writestr(cu.EMBEDDED_MAP, mapping_text(None))
        self.sys.builds["Game.aab"] = {"package": PKG, "ids": {OLD_NAME: AAB_ID}}
        same = self.mapping(pg=None)
        code, out = self.cli(same)
        self.assertEqual(code, 0, out)
        other = self.mapping(pg=None, body="com.example.Bar -> b.b:\n")
        code, out = self.cli(other)
        self.assertEqual(code, cu.EXIT_CHOICE, out)

    def test_apk_verified_by_source_file_marker(self):
        apk = self.apk(dex=("r8-map-id-" + MAP_A).encode())
        self.mapping()
        code, out = self.cli(apk)
        self.assertEqual(code, 0, out)
        self.assertIn(APK_ID.replace("-", ""), self.sys.uploads[0]["files"]["resource.xml"].decode())

    def test_apk_verified_by_r8_marker(self):
        apk = self.apk(dex=('~~R8{"backend":"dex","pg-map-id":"%s"}' % MAP_A).encode())
        self.mapping()
        code, out = self.cli(apk)
        self.assertEqual(code, 0, out)

    def test_apk_without_marker_stops(self):
        apk = self.apk()
        self.mapping()
        code, out = self.cli(apk)
        self.assertEqual(code, cu.EXIT_CHOICE, out)
        self.assertIn("--allow-unverified-mapping", out)
        self.assertNoUpload()

    def test_apk_without_marker_with_explicit_flag(self):
        apk = self.apk()
        self.mapping()
        code, out = self.cli(apk, "--allow-unverified-mapping")
        self.assertEqual(code, 0, out)
        self.assertIn("UNVERIFIED", out)

    def test_apk_with_other_marker_stops_even_with_the_flag(self):
        apk = self.apk(dex=("r8-map-id-" + MAP_B).encode())
        self.mapping()
        code, out = self.cli(apk, "--allow-unverified-mapping")
        self.assertEqual(code, cu.EXIT_CHOICE, out)
        self.assertNoUpload()

    def test_apk_picks_the_loose_mapping_with_its_id(self):
        apk = self.apk(dex=("r8-map-id-" + MAP_A).encode())
        self.mapping("Other_mapping.txt", pg=MAP_B)
        self.mapping()
        code, out = self.cli(apk)
        self.assertEqual(code, 0, out)
        self.assertEqual(self.sys.uploads[0]["files"]["mapping.txt"], mapping_text(MAP_A))

    def test_apk_with_two_marker_ids_stops(self):
        apk = self.apk(dex=("r8-map-id-%s\0r8-map-id-%s" % (MAP_A, MAP_B)).encode())
        self.mapping()
        code, out = self.cli(apk)
        self.assertEqual(code, cu.EXIT_CHOICE, out)

    def test_apk_marker_split_across_read_chunks(self):
        marker = ("r8-map-id-" + MAP_A).encode()
        ids = cu.scan_map_ids(io.BytesIO(b"x" * (cu.CHUNK - 20) + marker + b"\0" * 50))
        self.assertEqual(ids, {MAP_A})

    def test_apk_without_loose_mapping_reports_missing(self):
        apk = self.apk()
        self.symbols()
        code, out = self.cli(apk)
        self.assertEqual(code, 0, out)
        self.assertIn("Mapping:   not found", out)

    def test_build_without_crashlytics_id_stops(self):
        self.aab(build_id=None)
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_CHOICE, out)
        self.assertIn("build id", out)
        self.assertNoUpload()

    def test_all_zero_id_stops(self):
        self.aab(build_id="0" * 32, id_name=NEW_NAME)
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_CHOICE, out)
        self.assertNoUpload()

    def test_malformed_id_stops(self):
        self.aab(build_id="../../evil")
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_CHOICE, out)
        self.assertNoUpload()

    def test_new_resource_name_is_preferred(self):
        self.aab()
        new_id = "c" * 32
        self.sys.builds["Game.aab"]["ids"] = {OLD_NAME: AAB_ID, NEW_NAME: new_id}
        code, out = self.cli(self.folder)
        self.assertEqual(code, 0, out)
        xml = self.sys.uploads[0]["files"]["resource.xml"].decode()
        self.assertIn(new_id, xml)
        self.assertNotIn(AAB_ID.replace("-", ""), xml)


class SymbolPairing(Base):
    def uploaded_zip(self):
        found = [u["argv"][-1] for u in self.sys.uploads if "crashlytics:symbols:upload" in u["argv"]]
        return found[0] if found else None

    def test_elf_build_id_64_and_32(self):
        self.assertEqual(cu.elf_build_id(elf(ID64)), ID64)
        self.assertEqual(cu.elf_build_id(elf(ID32, bits=32)), ID32)

    def test_elf_without_a_readable_note(self):
        self.assertIsNone(cu.elf_build_id(b"elf"))
        self.assertIsNone(cu.elf_build_id(elf(ID64)[:100]))
        self.assertIsNone(cu.elf_build_id(b"\x7fELF" + b"\xff" * 200))

    def test_the_zip_with_the_builds_id_is_chosen_among_several(self):
        self.aab(libs=LIBS)
        right = self.symbols(libs=LIBS, mtime=1_600_000_000)
        self.symbols("Game-1.1.0-v8-IL2CPP.symbols.zip", libs=OTHER_LIBS)
        code, out = self.cli(self.folder)
        self.assertEqual(code, 0, out)
        self.assertEqual(self.uploaded_zip(), str(right))
        self.assertIn("build id match", out)

    def test_single_zip_of_another_build_is_refused(self):
        self.aab(libs=LIBS)
        self.symbols(libs=OTHER_LIBS)
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_CHOICE, out)
        self.assertIn(OTHER64, out)
        self.assertIn(ID64, out)
        self.assertNoUpload()

    def test_only_mapping_still_works_next_to_a_foreign_zip(self):
        self.aab(libs=LIBS)
        self.symbols(libs=OTHER_LIBS)
        code, out = self.cli(self.folder, "--only", "mapping")
        self.assertEqual(code, 0, out)
        self.assertEqual(len(self.sys.uploads), 1)

    def test_one_matching_abi_is_not_enough(self):
        self.aab(libs=LIBS)
        self.symbols(libs={"arm64-v8a": elf(ID64), "armeabi-v7a": elf(OTHER32, bits=32)})
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_CHOICE, out)
        self.assertNoUpload()

    def test_zip_missing_an_abi_of_the_build_is_refused(self):
        self.aab(libs=LIBS)
        self.symbols(libs={"arm64-v8a": elf(ID64)})
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_CHOICE, out)

    def test_sym_so_entries_are_read(self):
        self.aab(libs=LIBS)
        self.symbols(libs=LIBS, suffix=".sym.so")
        code, out = self.cli(self.folder)
        self.assertEqual(code, 0, out)
        self.assertIn("build id match", out)

    def test_several_matching_zips_take_the_newest(self):
        self.aab(libs=LIBS)
        self.symbols(libs=LIBS, mtime=1_600_000_000)
        newest = self.symbols("Game-1.1.0-v7-copy.symbols.zip", libs=LIBS, mtime=1_700_000_000)
        code, out = self.cli(self.folder)
        self.assertEqual(code, 0, out)
        self.assertEqual(self.uploaded_zip(), str(newest))

    def test_single_unreadable_zip_is_used_and_marked(self):
        self.aab(libs=LIBS)
        self.symbols()
        code, out = self.cli(self.folder)
        self.assertEqual(code, 0, out)
        self.assertIn("UNVERIFIED", out)

    def test_unreadable_zip_wins_over_a_foreign_one(self):
        self.aab(libs=LIBS)
        plain = self.symbols()
        self.symbols("Game-1.1.0-v8-IL2CPP.symbols.zip", libs=OTHER_LIBS)
        code, out = self.cli(self.folder)
        self.assertEqual(code, 0, out)
        self.assertEqual(self.uploaded_zip(), str(plain))

    def test_several_unreadable_zips_are_ambiguous(self):
        self.aab(libs=LIBS)
        self.symbols(), self.symbols("Game-1.1.0-v8-IL2CPP.symbols.zip")
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_CHOICE, out)
        self.assertNoUpload()

    def test_build_without_il2cpp_keeps_the_single_zip_rule(self):
        self.aab()
        only = self.symbols(libs=OTHER_LIBS)
        code, out = self.cli(self.folder)
        self.assertEqual(code, 0, out)
        self.assertEqual(self.uploaded_zip(), str(only))

    def test_direct_zip_selects_the_apk_it_belongs_to(self):
        self.aab(libs=OTHER_LIBS)
        self.apk(dex=("r8-map-id-" + MAP_A).encode(), libs=LIBS)
        self.mapping()
        chosen = self.symbols(libs=LIBS)
        code, out = self.cli(chosen)
        self.assertEqual(code, 0, out)
        xml = self.sys.uploads[0]["files"]["resource.xml"].decode()
        self.assertIn(APK_ID.replace("-", ""), xml)
        self.assertEqual(self.uploaded_zip(), str(chosen))

    def test_direct_zip_owned_by_aab_and_apk_takes_the_aab(self):
        self.aab(libs=LIBS)
        self.apk(libs=LIBS)
        chosen = self.symbols(libs=LIBS)
        code, out = self.cli(chosen)
        self.assertEqual(code, 0, out)
        self.assertIn("Build:     Game.aab", out)

    def test_direct_zip_owned_by_no_build_is_refused(self):
        self.aab(libs=LIBS)
        chosen = self.symbols(libs=OTHER_LIBS)
        code, out = self.cli(chosen)
        self.assertEqual(code, cu.EXIT_CHOICE, out)
        self.assertNoUpload()

    def test_symbols_option_of_another_build_is_refused(self):
        self.aab(libs=LIBS)
        self.symbols(libs=LIBS)
        wrong = self.symbols("Game-1.1.0-v8-IL2CPP.symbols.zip", libs=OTHER_LIBS)
        code, out = self.cli(self.folder, "--symbols", wrong)
        self.assertEqual(code, cu.EXIT_CHOICE, out)
        self.assertNoUpload()


class AppId(Base):
    def test_matched_by_package(self):
        self.services(self.project / "Assets" / "StreamingAssets",
                      [("1:1:android:aaa", "com.other"), (APP, PKG)])
        self.aab()
        code, out = self.cli(self.folder)
        self.assertEqual(code, 0, out)
        self.assertIn("--app=" + APP, self.sys.uploads[0]["argv"])

    def test_nothing_else_from_the_config_is_printed(self):
        self.aab(), self.symbols()
        code, out = self.cli(self.folder)
        self.assertEqual(code, 0, out)
        self.assertNotIn(UNPRINTED, out)

    def test_no_config_at_all(self):
        self.json.unlink()
        self.aab()
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_NOT_FOUND, out)
        self.assertIn("google-services.json", out)
        self.assertNoUpload()

    def test_no_client_for_the_package(self):
        self.aab(package="com.somebody.else")
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_NOT_FOUND, out)
        self.assertIn("com.somebody.else", out)
        self.assertNoUpload()

    def test_several_ids_for_the_package_stop_with_the_list(self):
        self.services(self.project / "Assets" / "Other", [("1:999:android:bbb", PKG)])
        self.aab()
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_CHOICE, out)
        self.assertIn(APP, out)
        self.assertIn("1:999:android:bbb", out)
        self.assertNoUpload()

    def test_same_id_in_two_files_is_fine(self):
        self.services(self.project / "Assets" / "Copy", [(APP, PKG)])
        self.aab()
        code, out = self.cli(self.folder)
        self.assertEqual(code, 0, out)

    def test_input_folder_config_comes_first(self):
        self.services(self.folder, [("1:5:android:ccc", PKG)])
        self.aab()
        code, out = self.cli(self.folder)
        self.assertEqual(code, 0, out)
        self.assertIn("--app=1:5:android:ccc", self.sys.uploads[0]["argv"])

    def test_app_config_option(self):
        explicit = self.services(self.tmp / "elsewhere", [("1:6:android:ddd", PKG)])
        self.aab()
        code, out = self.cli(self.folder, "--app-config", explicit)
        self.assertEqual(code, 0, out)
        self.assertIn("--app=1:6:android:ddd", self.sys.uploads[0]["argv"])

    def test_project_option(self):
        outside = self.tmp / "outside"
        outside.mkdir()
        self.folder = outside
        self.aab()
        code, out = self.cli(outside)
        self.assertEqual(code, cu.EXIT_NOT_FOUND, out)
        code, out = self.cli(outside, "--project", self.project)
        self.assertEqual(code, 0, out)

    def test_symbols_only_with_one_app_in_the_config(self):
        self.symbols()
        code, out = self.cli(self.folder)
        self.assertIn("--app=" + APP, self.sys.uploads[0]["argv"])

    def test_symbols_only_with_two_apps_needs_a_package(self):
        self.services(self.project / "Assets" / "StreamingAssets",
                      [("1:1:android:aaa", "com.other"), (APP, PKG)])
        self.symbols()
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_CHOICE, out)
        code, out = self.cli(self.folder, "--package", PKG)
        self.assertEqual(code, 0, out)

    def test_app_id_with_unexpected_shape_is_refused(self):
        self.services(self.project / "Assets" / "StreamingAssets", [("1:2:android:x & calc", PKG)])
        self.aab()
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_NOT_FOUND, out)
        self.assertNoUpload()

    def test_broken_json_is_reported(self):
        self.json.write_text("{", encoding="utf-8")
        self.aab()
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_NOT_FOUND, out)
        self.assertIn("cannot read", out)


class Execution(Base):
    def test_dry_run_never_starts_firebase(self):
        self.aab(), self.symbols()
        code, out = self.cli(self.folder, "--dry-run")
        self.assertEqual(code, 0, out)
        self.assertNoUpload()
        for argv in self.sys.calls:
            self.assertNotIn("firebase", Path(argv[0]).name)
            self.assertNotIn("npx", Path(argv[0]).name)

    def test_mapping_command_and_resource_file(self):
        self.aab()
        code, out = self.cli(self.folder)
        self.assertEqual(code, 0, out)
        call = self.sys.uploads[0]
        argv = call["argv"]
        self.assertEqual(argv[:3], ["C:/fake/firebase.exe", "crashlytics:mappingfile:upload", "--app=" + APP])
        self.assertTrue(argv[3].startswith("--resource-file="))
        self.assertEqual(Path(argv[4]).name, "mapping.txt")
        self.assertEqual(len(argv), 5)
        self.assertEqual(call["files"]["mapping.txt"], mapping_text(MAP_A))

    def test_resource_xml_has_the_compiled_name_and_the_name_firebase_reads(self):
        import xml.etree.ElementTree as ET
        self.aab()
        self.cli(self.folder)
        root = ET.fromstring(self.sys.uploads[0]["files"]["resource.xml"])
        values = {e.get("name"): e.text for e in root.findall("string")}
        plain = AAB_ID.replace("-", "")
        self.assertEqual(values, {NEW_NAME: plain, OLD_NAME: plain})

    def test_symbols_command(self):
        zip_path = self.symbols()
        code, out = self.cli(self.folder)
        self.assertEqual(self.sys.uploads[0]["argv"],
                         ["C:/fake/firebase.exe", "crashlytics:symbols:upload", "--app=" + APP, str(zip_path)])

    def test_temp_dir_is_the_cwd_and_is_deleted(self):
        self.aab()
        before = sorted(p.name for p in self.folder.iterdir())
        code, out = self.cli(self.folder)
        cwd = self.sys.uploads[0]["cwd"]
        self.assertIn("crashlytics-upload-", str(cwd))
        self.assertFalse(Path(cwd).exists())
        self.assertEqual(before, sorted(p.name for p in self.folder.iterdir()))

    def test_temp_dir_is_deleted_when_the_upload_fails(self):
        self.aab()
        self.sys.firebase_rc = 1
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_UPLOAD, out)
        self.assertFalse(Path(self.sys.uploads[0]["cwd"]).exists())

    def test_symbols_still_run_when_the_mapping_upload_fails(self):
        self.aab(), self.symbols()
        self.sys.firebase_rc = 1
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_UPLOAD, out)
        self.assertEqual(len(self.sys.uploads), 2)
        self.assertIn("mapping: FAILED", out)
        self.assertIn("symbols: FAILED", out)

    def test_not_logged_in_hint(self):
        self.symbols()
        self.sys.firebase_rc = 1
        self.sys.firebase_output = "Error: Failed to authenticate, have you run firebase login?"
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_UPLOAD, out)
        self.assertIn("firebase login --reauth", out)

    def test_child_path_starts_with_the_working_java(self):
        self.symbols()
        self.cli(self.folder)
        env = self.sys.uploads[0]["env"]
        self.assertTrue(env["PATH"].startswith(str(self.sys.java_path.parent) + os.pathsep))
        self.assertEqual(env["JAVA_HOME"], str(self.sys.java_path.parent.parent))

    def test_no_java(self):
        self.symbols()
        self.sys.java_candidates_value = []
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_TOOL, out)
        self.assertIn("Java", out)
        self.assertNoUpload()

    def test_java_8_cannot_read_an_aab(self):
        self.aab()
        self.sys.java_version = 'java version "1.8.0_401"'
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_TOOL, out)
        self.assertIn("Java 11", out)

    def test_java_8_is_enough_for_symbols(self):
        self.symbols()
        self.sys.java_version = 'java version "1.8.0_401"'
        code, out = self.cli(self.folder)
        self.assertEqual(code, 0, out)

    def test_no_bundletool(self):
        self.aab()
        self.sys.environ.pop("BUNDLETOOL_JAR")
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_TOOL, out)
        self.assertIn("bundletool", out)

    def test_no_aapt2(self):
        apk = self.apk(dex=("r8-map-id-" + MAP_A).encode())
        self.mapping()
        del self.sys.binaries["aapt2"]
        code, out = self.cli(apk)
        self.assertEqual(code, cu.EXIT_TOOL, out)
        self.assertIn("aapt2", out)

    def test_npx_fallback(self):
        self.symbols()
        self.sys.binaries = {"npx": "C:/fake/npx.cmd"}
        code, out = self.cli(self.folder)
        self.assertEqual(code, 0, out)
        self.assertEqual(self.sys.uploads[0]["argv"][:4],
                         ["C:/fake/npx.cmd", "-y", "firebase-tools@15.32.1", "crashlytics:symbols:upload"])

    def test_no_firebase_and_no_npx(self):
        self.symbols()
        self.sys.binaries = {}
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_TOOL, out)
        self.assertIn("firebase-tools", out)

    def test_cmd_shim_refuses_metacharacters_in_a_path(self):
        self.symbols("a&calc.symbols.zip")
        self.sys.binaries["firebase"] = "C:/fake/firebase.cmd"
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_TOOL, out)
        self.assertIn("cmd.exe", out)
        self.assertNoUpload()

    def test_exe_accepts_the_same_path(self):
        self.symbols("a&calc.symbols.zip")
        code, out = self.cli(self.folder)
        self.assertEqual(code, 0, out)

    def test_cmd_shim_is_checked_before_the_first_upload(self):
        self.aab(), self.symbols("a%b.symbols.zip")
        self.sys.binaries["firebase"] = "C:/fake/firebase.cmd"
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_TOOL, out)
        self.assertNoUpload()


class Ios(Base):
    def setUp(self):
        super().setUp()
        self.json.unlink()
        self.plist = self.gsp(self.folder, IOS_APP)
        self.tool = FakeSystem._touch(self.tmp / "tools" / "upload-symbols")
        self.sys.platform = "darwin"
        self.sys.binaries["upload-symbols"] = str(self.tool)
        self.runs = []
        original = self.sys.run

        def run(argv, env=None, cwd=None, stream=False):
            if Path(str(argv[0])).name == "upload-symbols":
                self.runs.append([str(a) for a in argv])
                return 0, "ok"
            return original(argv, env=env, cwd=cwd, stream=stream)
        self.sys.run = run

    def gsp(self, folder, app):
        folder.mkdir(parents=True, exist_ok=True)
        path = folder / "GoogleService-Info.plist"
        path.write_bytes(plistlib.dumps({"GOOGLE_APP_ID": app, "BUNDLE_ID": PKG, "UNRELATED": UNPRINTED}))
        return path

    def dsym(self, name):
        path = self.folder / name
        path.mkdir()
        return path

    def test_dsym_folder(self):
        a, b = self.dsym("Game.app.dSYM"), self.dsym("UnityFramework.framework.dSYM")
        code, out = self.cli(self.folder)
        self.assertEqual(code, 0, out)
        self.assertEqual(self.runs, [[str(self.tool), "-gsp", str(self.plist), "-p", "ios", str(a)],
                                     [str(self.tool), "-gsp", str(self.plist), "-p", "ios", str(b)]])
        self.assertIn(IOS_APP, out)
        self.assertNotIn(UNPRINTED, out)

    def test_direct_dsym(self):
        self.dsym("Game.app.dSYM")
        b = self.dsym("UnityFramework.framework.dSYM")
        code, out = self.cli(b)
        self.assertEqual(code, 0, out)
        self.assertEqual([r[-1] for r in self.runs], [str(b)])

    def test_dsym_zip(self):
        z = self.folder / "Game.dSYM.zip"
        z.write_bytes(b"x")
        code, out = self.cli(z)
        self.assertEqual(code, 0, out)
        self.assertEqual(self.runs[0][-1], str(z))

    def test_two_dsym_zips_are_ambiguous(self):
        (self.folder / "A.dSYM.zip").write_bytes(b"x")
        (self.folder / "B.dSYM.zip").write_bytes(b"x")
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_CHOICE, out)
        self.assertEqual(self.runs, [])

    def test_dry_run_runs_nothing(self):
        self.dsym("Game.app.dSYM")
        code, out = self.cli(self.folder, "--dry-run")
        self.assertEqual(code, 0, out)
        self.assertEqual(self.runs, [])
        self.assertIn("-gsp", out)

    def test_not_macos(self):
        self.dsym("Game.app.dSYM")
        self.sys.platform = "win32"
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_TOOL, out)
        self.assertIn("macOS", out)

    def test_binary_not_found(self):
        self.dsym("Game.app.dSYM")
        del self.sys.binaries["upload-symbols"]
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_TOOL, out)
        self.assertIn("upload-symbols", out)

    def test_android_and_ios_in_one_folder_are_ambiguous(self):
        self.dsym("Game.app.dSYM")
        self.aab()
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_CHOICE, out)

    def test_two_plists_with_different_ids_stop(self):
        self.plist.unlink()
        self.gsp(self.project / "Assets" / "A", IOS_APP)
        self.gsp(self.project / "Assets" / "B", "1:2:ios:abcdef")
        self.dsym("Game.app.dSYM")
        code, out = self.cli(self.folder)
        self.assertEqual(code, cu.EXIT_CHOICE, out)
        self.assertIn(IOS_APP, out)
        self.assertIn("1:2:ios:abcdef", out)


class SystemTools(unittest.TestCase):
    def test_java_major(self):
        self.assertEqual(cu.java_major('java version "1.8.0_401"'), 8)
        self.assertEqual(cu.java_major('openjdk version "17.0.9" 2023-10-17'), 17)
        self.assertEqual(cu.java_major('openjdk version "21" 2023-09-19'), 21)
        self.assertIsNone(cu.java_major("not java"))

    def test_android_players_prefers_the_project_editor_version(self):
        root = Path(tempfile.mkdtemp(prefix="cu-test-")).resolve()
        self.addCleanup(shutil.rmtree, root, True)
        hub = root / "Unity" / "Hub" / "Editor"
        for version in ("6000.0.10f1", "6000.0.83f1", "6000.1.2f1"):
            (hub / version / "Editor" / "Data" / "PlaybackEngines" / "AndroidPlayer").mkdir(parents=True)
        project = root / "game"
        (project / "ProjectSettings").mkdir(parents=True)
        (project / "ProjectSettings" / "ProjectVersion.txt").write_text("m_EditorVersion: 6000.0.83f1\n")
        system = cu.System(platform="win32", environ={"ProgramFiles": str(root)}, home=root, out=io.StringIO())
        players = system.android_players(project)
        self.assertEqual(len(players), 3)
        self.assertIn("6000.0.83f1", str(players[0]))


if __name__ == "__main__":
    unittest.main()
