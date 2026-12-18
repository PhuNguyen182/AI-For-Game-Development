#!/usr/bin/env python3
"""Upload native symbols and the R8/ProGuard mapping of a mobile build to Firebase Crashlytics.

    python3 -I crashlytics_upload.py <folder or build/mapping/symbol file> [--dry-run] [options]

The whole plan is resolved and checked before the first upload. A mapping is paired with the build it belongs
to: for an AAB the mapping and the Crashlytics build id both come from the bundle, for an APK the mapping's
pg_map_id must equal the id R8 wrote into the dex files. A symbols zip is paired by the GNU build id of
libil2cpp.so, which the stripped library in the build shares with the unstripped one in the zip.
--dry-run prints the plan and starts no uploader.
"""
import argparse
import hashlib
import json
import os
import plistlib
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

EXIT_OK = 0
EXIT_NOT_FOUND = 1
# 2 is argparse's usage error.
EXIT_CHOICE = 3
EXIT_TOOL = 4
EXIT_UPLOAD = 5

FIREBASE_TOOLS = "firebase-tools@15.32.1"
EMBEDDED_MAP = "BUNDLE-METADATA/com.android.tools.build.obfuscation/proguard.map"
# firebase-tools' buildtools jar (3.0.3) reads only this name from --resource-file, whatever name the build compiled.
FIREBASE_ID_NAME = "com.google.firebase.crashlytics.mapping_file_id"
ID_NAMES = (FIREBASE_ID_NAME, "com.crashlytics.android.build_id")
ID_SHAPE = re.compile(r"[0-9a-fA-F][0-9a-fA-F-]{15,63}")
APP_ID_SHAPE = re.compile(r"\d+:\d+:(android|ios):[0-9a-fA-F]+")
DEX_NAME = re.compile(r"(?:[^/]+/dex/)?classes\d*\.dex")
# R8 records the mapping id in its dex marker (older) and/or in the SourceFile attribute (R8 8.x+).
DEX_MAP_ID = re.compile(rb'"pg-map-id":"([0-9a-f]{7,64})"|r8-map-id-([0-9a-f]{7,64})')
CHUNK = 1 << 20
OVERLAP = 128
BUILD_LIB = re.compile(r"(?:base/)?lib/(?P<abi>[^/]+)/libil2cpp\.so")
SYMBOLS_LIB = re.compile(r"(?P<abi>[^/]+)/libil2cpp(?:\.sym)?\.so(?:\.dbg|\.sym)?")
ABI_DIRS = ("arm64-v8a", "armeabi-v7a", "x86", "x86_64")
CMD_METACHARACTERS = re.compile(r'[&|<>^%!"\r\n]')
AUTH_FAILURE = re.compile(r"firebase login|not logged in|failed to authenticate|credentials are no longer valid", re.I)


class Halt(Exception):
    code = EXIT_NOT_FOUND
    label = "ERROR"


class NotFound(Halt):
    pass


class NeedsChoice(Halt):
    code = EXIT_CHOICE
    label = "STOP"


class ToolMissing(Halt):
    code = EXIT_TOOL


def java_major(version_output):
    m = re.search(r'version "(\d+)(?:\.(\d+))?', version_output)
    if not m:
        return None
    major = int(m.group(1))
    return int(m.group(2) or 0) if major == 1 else major


class System:
    """Everything that touches the host: processes, PATH and installed tools. Tests replace it."""

    def __init__(self, platform=None, environ=None, home=None, out=None):
        self.platform = platform or sys.platform
        self.environ = dict(os.environ) if environ is None else environ
        self.home = Path(home) if home else Path.home()
        self.out = out or sys.stdout

    def say(self, text=""):
        print(text, file=self.out, flush=True)

    def which(self, name):
        return shutil.which(name, path=self.env_value("PATH"))

    def env_key(self, name):
        if self.platform == "win32":
            for key in self.environ:
                if key.upper() == name.upper():
                    return key
        return name

    def env_value(self, name):
        return self.environ.get(self.env_key(name))

    def run(self, argv, env=None, cwd=None, stream=False):
        process = subprocess.Popen([str(a) for a in argv], env=env, cwd=cwd, stdin=subprocess.DEVNULL,
                                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        lines = []
        with process:
            for raw in process.stdout:
                line = raw.decode("utf-8", "replace")
                lines.append(line)
                if stream:
                    self.say("    " + line.rstrip())
        return process.returncode, "".join(lines)

    def editor_roots(self):
        roots = []
        if self.platform == "win32":
            for var in ("ProgramFiles", "ProgramW6432"):
                if self.env_value(var):
                    roots.append(Path(self.env_value(var)) / "Unity" / "Hub" / "Editor")
            config = self.env_value("APPDATA")
            config = Path(config) / "UnityHub" if config else None
        elif self.platform == "darwin":
            roots.append(Path("/Applications/Unity/Hub/Editor"))
            config = self.home / "Library" / "Application Support" / "UnityHub"
        else:
            roots.append(self.home / "Unity" / "Hub" / "Editor")
            config = self.home / ".config" / "UnityHub"
        if config and (config / "secondaryInstallPath.json").is_file():
            try:
                extra = json.loads((config / "secondaryInstallPath.json").read_text(encoding="utf-8"))
            except (ValueError, OSError):
                extra = None
            if isinstance(extra, str) and extra:
                roots.append(Path(extra))
        return list(dict.fromkeys(roots))

    def android_players(self, project):
        wanted = None
        if project:
            version_file = project / "ProjectSettings" / "ProjectVersion.txt"
            if version_file.is_file():
                m = re.search(r"m_EditorVersion:\s*(\S+)", version_file.read_text(encoding="utf-8", errors="replace"))
                wanted = m.group(1) if m else None
        found = []
        for root in self.editor_roots():
            if not root.is_dir():
                continue
            for editor in root.iterdir():
                for tail in (("Editor", "Data", "PlaybackEngines", "AndroidPlayer"), ("PlaybackEngines", "AndroidPlayer")):
                    player = editor.joinpath(*tail)
                    if player.is_dir():
                        found.append((editor.name == wanted, editor.name, player))
                        break
        found.sort(key=lambda t: (t[0], natural(t[1])), reverse=True)
        return [player for _, _, player in found]

    def java_candidates(self, project):
        exe = "java.exe" if self.platform == "win32" else "java"
        paths = []
        if self.env_value("JAVA_HOME"):
            paths.append(Path(self.env_value("JAVA_HOME")) / "bin" / exe)
        paths += [player / "OpenJDK" / "bin" / exe for player in self.android_players(project)]
        if self.platform == "win32" and self.env_value("ProgramFiles"):
            paths.append(Path(self.env_value("ProgramFiles")) / "Android" / "Android Studio" / "jbr" / "bin" / exe)
        elif self.platform == "darwin":
            paths.append(Path("/Applications/Android Studio.app/Contents/jbr/Contents/Home/bin/java"))
        found = [str(p) for p in paths if p.is_file()]
        if self.which("java"):
            found.append(self.which("java"))
        return list(dict.fromkeys(found))

    def aapt2_candidates(self, project):
        exe = "aapt2.exe" if self.platform == "win32" else "aapt2"
        found = [self.which("aapt2")] if self.which("aapt2") else []
        sdks = [Path(self.env_value(v)) for v in ("ANDROID_HOME", "ANDROID_SDK_ROOT") if self.env_value(v)]
        if self.platform == "win32" and self.env_value("LOCALAPPDATA"):
            sdks.append(Path(self.env_value("LOCALAPPDATA")) / "Android" / "Sdk")
        elif self.platform == "darwin":
            sdks.append(self.home / "Library" / "Android" / "sdk")
        else:
            sdks.append(self.home / "Android" / "Sdk")
        sdks += [player / "SDK" for player in self.android_players(project)]
        for sdk in sdks:
            tools = sdk / "build-tools"
            if tools.is_dir():
                for version in sorted(tools.iterdir(), key=lambda p: natural(p.name), reverse=True):
                    if (version / exe).is_file():
                        found.append(str(version / exe))
        return list(dict.fromkeys(found))


def natural(text):
    return [(1, int(part), "") if part.isdigit() else (0, 0, part) for part in re.split(r"(\d+)", text)]


class Tools:
    """Lazily resolved external tools, so a symbols-only run never asks for bundletool or aapt2."""

    def __init__(self, system, args, project):
        self.system, self.args, self.project = system, args, project
        self._javas = None

    def javas(self):
        if self._javas is None:
            candidates = [self.args.java] if self.args.java else self.system.java_candidates(self.project)
            self._javas = []
            for path in candidates:
                try:
                    rc, out = self.system.run([path, "-version"])
                except OSError:
                    continue
                major = java_major(out) if rc == 0 else None
                if major:
                    self._javas.append((path, major))
        return self._javas

    def java(self, minimum=8):
        for path, major in self.javas():
            if major >= minimum:
                return path
        raise ToolMissing("No working Java %d or newer found (tried --java, JAVA_HOME, Unity's OpenJDK, Android Studio, "
                          "PATH). Install the Unity Android Build Support module or pass --java <path to java>." % minimum)

    def bundletool(self):
        explicit = self.args.bundletool or self.system.env_value("BUNDLETOOL_JAR")
        candidates = [explicit] if explicit else []
        for player in ([] if explicit else self.system.android_players(self.project)):
            jars = sorted((player / "Tools").glob("bundletool-all-*.jar"), key=lambda p: natural(p.name), reverse=True)
            candidates += [str(j) for j in jars]
        for path in candidates:
            if os.path.isfile(path):
                return path
        raise ToolMissing("bundletool not found, so the Crashlytics build id of the .aab cannot be read. Pass "
                          "--bundletool <bundletool.jar>, set BUNDLETOOL_JAR, or install Unity's Android Build Support.")

    def aapt2(self):
        candidates = [self.args.aapt2] if self.args.aapt2 else self.system.aapt2_candidates(self.project)
        for path in candidates:
            if os.path.isfile(path):
                return path
        raise ToolMissing("aapt2 not found, so the Crashlytics build id of the .apk cannot be read. Pass --aapt2 <path>, "
                          "set ANDROID_HOME, or install Android build-tools.")

    def query(self, argv):
        rc, out = self.system.run(argv)
        if rc != 0:
            raise ToolMissing("%s failed (exit %s):\n%s" % (Path(str(argv[0])).name, rc, out.strip()[-1500:]))
        return out


class Build:
    """One .aab or .apk and what can be read from it."""

    def __init__(self, path, tools):
        self.path, self.tools = path, tools
        self.is_aab = path.suffix.lower() == ".aab"
        self._cache = {}
        self.has_embedded_map = False
        self.embedded_pg_id = None
        if self.is_aab:
            with open_zip(path) as z:
                self.has_embedded_map = EMBEDDED_MAP in z.namelist()
                if self.has_embedded_map:
                    with z.open(EMBEDDED_MAP) as stream:
                        self.embedded_pg_id = header_pg_id(stream)

    def _bundletool(self, *args):
        return self.tools.query([self.tools.java(minimum=11), "-jar", self.tools.bundletool(), "dump", *args])

    def package(self):
        if "package" not in self._cache:
            if self.is_aab:
                out = self._bundletool("manifest", "--bundle=%s" % self.path, "--xpath=/manifest/@package")
            else:
                out = self.tools.query([self.tools.aapt2(), "dump", "packagename", str(self.path)])
            lines = [line.strip() for line in out.splitlines() if re.fullmatch(r"\s*[A-Za-z][\w.]*\s*", line)]
            if not lines:
                raise ToolMissing("could not read the package name from %s" % self.path.name)
            self._cache["package"] = lines[-1]
        return self._cache["package"]

    def build_id(self):
        """(resource name, value) compiled into this build, or (None, None)."""
        if "id" not in self._cache:
            self._cache["id"] = (None, None)
            values = {}
            if not self.is_aab:
                current = None
                for line in self.tools.query([self.tools.aapt2(), "dump", "resources", str(self.path)]).splitlines():
                    header = re.match(r"\s*resource 0x[0-9a-fA-F]+ string/(\S+)", line)
                    if header:
                        current = header.group(1)
                    elif current in ID_NAMES and current not in values:
                        value = re.match(r'\s*\(\)\s+"(.*)"', line)
                        if value:
                            values[current] = value.group(1)
            for name in ID_NAMES:
                if self.is_aab:
                    out = self._bundletool("resources", "--bundle=%s" % self.path, "--resource=string/%s" % name, "--values")
                    m = re.search(r'\(default\) - \[STR\] "(.*)"', out)
                    if m:
                        values[name] = m.group(1)
                if name in values:
                    self._cache["id"] = (name, values[name])
                    break
        return self._cache["id"]

    def usable_build_id(self):
        name, value = self.build_id()
        if value is None:
            raise NeedsChoice("%s carries no Crashlytics build id resource (%s): there is no id to upload a mapping under."
                              % (self.path.name, " or ".join(ID_NAMES)))
        if not ID_SHAPE.fullmatch(value) or not value.replace("0", "").replace("-", ""):
            raise NeedsChoice("%s has an unusable Crashlytics build id %r in string/%s (expected a non-zero hex or UUID id)."
                              % (self.path.name, value[:80], name))
        return name, value

    def map_ids(self):
        """pg_map_ids this build claims. Empty means the build does not say which mapping is its own."""
        if "maps" not in self._cache:
            if self.embedded_pg_id:
                self._cache["maps"] = {self.embedded_pg_id}
            else:
                ids = set()
                with open_zip(self.path) as z:
                    for entry in z.namelist():
                        if DEX_NAME.fullmatch(entry):
                            with z.open(entry) as stream:
                                ids |= scan_map_ids(stream)
                self._cache["maps"] = ids
        return self._cache["maps"]

    def lib_ids(self):
        """ABI -> GNU build id of libil2cpp.so. Empty when the build has none that can be read."""
        if "libs" not in self._cache:
            self._cache["libs"] = il2cpp_ids(self.path, BUILD_LIB)
        return self._cache["libs"]

    def owns(self, mapping):
        """True when this build proves that the loose mapping file is its own."""
        pg_id = file_pg_id(mapping)
        if self.has_embedded_map and not (self.embedded_pg_id and pg_id):
            with open_zip(self.path) as z, z.open(EMBEDDED_MAP) as embedded, open(mapping, "rb") as loose:
                return sha256(embedded) == sha256(loose)
        return pg_id is not None and self.map_ids() == {pg_id}

    def describe(self):
        ids = sorted(self.map_ids())
        return "%s (%s)" % (self.path.name, "pg_map_id " + ", ".join(ids) if ids else "no mapping id in the build")


def elf_build_id(data):
    """The GNU build id in the head of an ELF file, or None. The note sits next to the program headers."""
    if len(data) < 64 or data[:4] != b"\x7fELF" or data[5] != 1:
        return None
    try:
        if data[4] == 2:
            (table,), (size, count) = struct.unpack_from("<Q", data, 32), struct.unpack_from("<HH", data, 54)
        else:
            (table,), (size, count) = struct.unpack_from("<I", data, 28), struct.unpack_from("<HH", data, 42)
        for index in range(count):
            header = table + index * size
            if struct.unpack_from("<I", data, header)[0] != 4:  # PT_NOTE
                continue
            if data[4] == 2:
                (at,), (length,) = struct.unpack_from("<Q", data, header + 8), struct.unpack_from("<Q", data, header + 32)
            else:
                (at,), (length,) = struct.unpack_from("<I", data, header + 4), struct.unpack_from("<I", data, header + 16)
            end = min(at + length, len(data))
            while at + 12 <= end:
                namesz, descsz, kind = struct.unpack_from("<III", data, at)
                desc = at + 12 + (namesz + 3 & ~3)
                if desc + descsz > len(data):
                    break
                if kind == 3 and namesz == 4 and data[at + 12:at + 16] == b"GNU\0" and descsz:
                    return data[desc:desc + descsz].hex()
                at = desc + (descsz + 3 & ~3)
    except struct.error:
        pass
    return None


def il2cpp_ids(path, pattern):
    ids = {}
    try:
        with zipfile.ZipFile(path) as z:
            for info in z.infolist():
                m = pattern.fullmatch(info.filename)
                if not m or m.group("abi") in ids:
                    continue
                with z.open(info) as stream:
                    found = elf_build_id(stream.read(CHUNK))
                if found:
                    ids[m.group("abi")] = found
    except (zipfile.BadZipFile, OSError):
        return {}
    return ids


def same_binaries(build_ids, zip_ids):
    return all(zip_ids.get(abi) == value for abi, value in build_ids.items())


def describe_ids(ids):
    return ", ".join("%s %s" % pair for pair in sorted(ids.items())) or "no readable build id"


def open_zip(path):
    try:
        return zipfile.ZipFile(path)
    except (zipfile.BadZipFile, OSError) as error:
        raise NotFound("cannot read %s as a zip archive: %s" % (path.name, error))


def header_pg_id(stream):
    for _ in range(200):
        line = stream.readline(4096)
        if not line.startswith(b"#"):
            break
        m = re.match(rb"#\s*pg_map_id:\s*([0-9a-fA-F]+)", line)
        if m:
            return m.group(1).decode().lower()
    return None


def file_pg_id(path):
    with open(path, "rb") as stream:
        return header_pg_id(stream)


def scan_map_ids(stream):
    ids, tail = set(), b""
    while True:
        chunk = stream.read(CHUNK)
        window = tail + chunk
        for m in DEX_MAP_ID.finditer(window):
            # A match touching the end of the window may be cut short; the overlap re-reads it whole.
            if chunk and m.end() == len(window):
                continue
            ids.add((m.group(1) or m.group(2)).decode())
        if not chunk:
            return ids
        tail = window[-OVERLAP:]


def sha256(stream):
    digest = hashlib.sha256()
    for chunk in iter(lambda: stream.read(CHUNK), b""):
        digest.update(chunk)
    return digest.hexdigest()


def classify(path):
    name = path.name.lower()
    if path.is_dir():
        return "dsym" if name.endswith(".dsym") else "dir"
    if name.endswith(".dsym.zip"):
        return "dsym"
    return {".aab": "build", ".apk": "build", ".txt": "mapping", ".zip": "symbols", ".so": "symbols"}.get(path.suffix.lower())


def holds_native_libs(folder):
    places = [folder] + [folder / abi for abi in ABI_DIRS]
    return any(p.is_dir() and any(f.suffix.lower() == ".so" and f.is_file() for f in p.iterdir()) for p in places)


class Scan:
    """What sits directly in one folder. Subfolders are never searched for candidates to upload."""

    def __init__(self, folder):
        self.folder = folder
        self.aabs, self.apks, self.mappings, self.symbol_zips, self.dsyms, self.dsym_zips = [], [], [], [], [], []
        for p in sorted(folder.iterdir()):
            name = p.name.lower()
            if p.is_dir():
                if name.endswith(".dsym"):
                    self.dsyms.append(p)
            elif name.endswith(".aab"):
                self.aabs.append(p)
            elif name.endswith(".apk"):
                self.apks.append(p)
            elif name.endswith(".dsym.zip"):
                self.dsym_zips.append(p)
            elif name.endswith("symbols.zip"):
                self.symbol_zips.append(p)
            elif name.endswith(".txt") and "mapping" in name:
                self.mappings.append(p)

    def android(self):
        return self.aabs + self.apks + self.mappings + self.symbol_zips

    def ios(self):
        return self.dsyms + self.dsym_zips


def listing(paths):
    return "".join("\n  - %s" % p for p in paths)


def find_project(start, explicit):
    if explicit:
        project = Path(explicit).resolve()
        if not (project / "Assets").is_dir():
            raise NotFound("--project %s has no Assets/ folder" % project)
        return project
    for folder in [start, *start.parents]:
        if (folder / "Assets").is_dir() and (folder / "ProjectSettings").is_dir():
            return folder
    return None


def config_files(name, folder, project, explicit):
    if explicit:
        path = Path(explicit).resolve()
        if not path.is_file():
            raise NotFound("--app-config %s does not exist" % path)
        return [path]
    if (folder / name).is_file():
        return [folder / name]
    found = sorted((project / "Assets").rglob(name)) if project else []
    if not found:
        where = "%s and %s" % (folder, project / "Assets") if project else "%s (no Unity project encloses it)" % folder
        raise NotFound("No %s in %s. Pass --app-config <path> or --project <Unity project root>." % (name, where))
    return found


def android_app_id(files, package):
    matches = {}
    for path in files:
        try:
            data = json.loads(path.read_text(encoding="utf-8-sig"))
            clients = [c["client_info"] for c in data["client"]]
            pairs = [(c["mobilesdk_app_id"], c["android_client_info"]["package_name"]) for c in clients]
        except (ValueError, KeyError, TypeError, OSError) as error:
            raise NotFound("cannot read app ids from %s (%s)" % (path, type(error).__name__))
        for app_id, client_package in pairs:
            if package is None or client_package == package:
                matches.setdefault(app_id, (client_package, path))
    if not matches:
        raise NotFound("No client for package %s in:%s" % (package, listing(files)))
    if len(matches) > 1:
        rows = ["%s  package %s  from %s" % (i, p, f) for i, (p, f) in matches.items()]
        hint = "--app-config <path>" if package else "--package <application id>"
        raise NeedsChoice("Several Firebase app ids match; pick one with %s:%s" % (hint, listing(rows)))
    app_id, (client_package, path) = next(iter(matches.items()))
    if not APP_ID_SHAPE.fullmatch(app_id):
        raise NotFound("mobilesdk_app_id in %s is not a Firebase app id" % path)
    return app_id, client_package, path


def ios_app_id(files, bundle):
    matches = {}
    for path in files:
        try:
            with open(path, "rb") as stream:
                data = plistlib.load(stream)
            app_id, bundle_id = data["GOOGLE_APP_ID"], data.get("BUNDLE_ID")
        except (ValueError, KeyError, TypeError, OSError, plistlib.InvalidFileException) as error:
            raise NotFound("cannot read GOOGLE_APP_ID from %s (%s)" % (path, type(error).__name__))
        if bundle is None or bundle_id == bundle:
            matches.setdefault(app_id, (bundle_id, path))
    if not matches:
        raise NotFound("No GoogleService-Info.plist for bundle id %s in:%s" % (bundle, listing(files)))
    if len(matches) > 1:
        rows = ["%s  bundle %s  from %s" % (i, b, f) for i, (b, f) in matches.items()]
        raise NeedsChoice("Several Firebase app ids match; pick one with --app-config <path>:%s" % listing(rows))
    app_id, (bundle_id, path) = next(iter(matches.items()))
    if not APP_ID_SHAPE.fullmatch(app_id):
        raise NotFound("GOOGLE_APP_ID in %s is not a Firebase app id" % path)
    return app_id, bundle_id, path


def select_build(scan, direct, kind, tools, want_mapping):
    if kind == "build":
        return Build(direct, tools)
    builds = scan.aabs + scan.apks
    if kind == "symbols" and builds and direct.suffix.lower() == ".zip":
        owner = symbols_owner(direct, [Build(p, tools) for p in builds])
        if owner:
            return owner
    if kind == "mapping" and want_mapping and builds:
        return owner_of(direct, [Build(p, tools) for p in builds])
    for group, label in ((scan.aabs, ".aab"), (scan.apks, ".apk")):
        if len(group) == 1:
            return Build(group[0], tools)
        if len(group) > 1:
            if not want_mapping:
                return None
            raise NeedsChoice("Several %s files in %s; pass the path of the one you mean:%s" % (label, scan.folder, listing(group)))
    return None


def symbols_owner(archive, builds):
    """The build whose libil2cpp.so this archive holds symbols for, or None when that cannot be told."""
    zip_ids = il2cpp_ids(archive, SYMBOLS_LIB)
    readable = [b for b in builds if b.lib_ids()]
    if not zip_ids or not readable:
        return None
    owners = [b for b in readable if same_binaries(b.lib_ids(), zip_ids)]
    for group in ([b for b in owners if b.is_aab], [b for b in owners if not b.is_aab]):
        if len(group) == 1:
            return group[0]
        if len(group) > 1:
            raise NeedsChoice("%s belongs to several builds; pass the path of the build you mean, with --symbols %s:%s"
                              % (archive.name, archive.name, listing(b.path for b in group)))
    if len(readable) == len(builds):
        raise NeedsChoice("%s holds symbols of another build (%s). No build next to it has that libil2cpp.so:%s"
                          % (archive.name, describe_ids(zip_ids),
                             listing("%s (%s)" % (b.path.name, describe_ids(b.lib_ids())) for b in builds)))
    return None


def owner_of(mapping, builds):
    owners = [b for b in builds if b.owns(mapping)]
    for group in ([b for b in owners if b.is_aab], [b for b in owners if not b.is_aab]):
        if len(group) == 1:
            return group[0]
        if len(group) > 1:
            raise NeedsChoice("%s belongs to several builds, each with its own build id; pass the path of the build you mean:%s"
                              % (mapping.name, listing(b.path for b in group)))
    if len(builds) == 1 and not builds[0].has_embedded_map and not builds[0].map_ids():
        return builds[0]
    raise NeedsChoice("%s (pg_map_id %s) does not belong to any build next to it:%s"
                      % (mapping.name, file_pg_id(mapping) or "none", listing(b.describe() for b in builds)))


class Plan:
    def __init__(self, source):
        self.source = source
        self.platform = "Android"
        self.app_id = self.app_detail = None
        self.build = self.id_name = self.build_id = None
        self.mapping_path = None
        self.mapping_embedded = False
        self.mapping_line = "not found"
        self.symbols = []
        self.symbols_line = "not found"
        self.notes = []
        self.plist = None


def select_mapping(plan, scan, direct, kind, build, allow_unverified):
    loose = [direct] if kind == "mapping" else scan.mappings
    if build is None:
        if loose:
            raise NeedsChoice("Found a mapping file but no .aab or .apk next to it to read the Crashlytics build id from:%s\n"
                              "Put the path of its build here instead, or pass --only symbols." % listing(loose))
        return
    if build.has_embedded_map:
        if kind == "mapping" and not build.owns(direct):
            raise NeedsChoice("%s (pg_map_id %s) does not belong to %s" % (direct.name, file_pg_id(direct) or "none", build.describe()))
        plan.mapping_path, plan.mapping_embedded = build.path, True
        pg_id = build.embedded_pg_id
        plan.mapping_line = "embedded in %s (%s)" % (build.path.name, "pg_map_id " + pg_id if pg_id else "no pg_map_id header")
        for path in loose:
            if build.owns(path):
                plan.notes.append("%s matches the embedded mapping." % path.name)
            else:
                plan.notes.append("%s does NOT match the mapping of %s (pg_map_id %s); it is ignored and the embedded mapping is used."
                                  % (path.name, build.path.name, file_pg_id(path) or "none"))
        return
    if not loose:
        return
    owned = [p for p in loose if build.owns(p)]
    if owned:
        if len(owned) > 1:
            raise NeedsChoice("Several mapping files carry the pg_map_id of %s; pass the path of the one you mean:%s"
                              % (build.path.name, listing(owned)))
        plan.mapping_path = owned[0]
        plan.mapping_line = "%s (pg_map_id %s, verified against the dex files of %s)" % (owned[0].name, file_pg_id(owned[0]), build.path.name)
        return
    ids = sorted(build.map_ids())
    found = listing("%s (pg_map_id %s)" % (p.name, file_pg_id(p) or "none") for p in loose)
    if len(ids) == 1 and all(file_pg_id(p) for p in loose):
        raise NeedsChoice("%s was built with pg_map_id %s, and no mapping file here has that id:%s" % (build.path.name, ids[0], found))
    why = "its dex files name several mapping ids (%s)" % ", ".join(ids) if len(ids) > 1 else \
          "its dex files name no mapping id" if not ids else "the mapping file has no pg_map_id header"
    if not allow_unverified or len(loose) != 1:
        raise NeedsChoice("Cannot prove that a mapping file here belongs to %s: %s.%s\nA wrong pairing uploads fine and "
                          "deobfuscates nothing. Pass the .aab instead, or --allow-unverified-mapping with exactly one mapping "
                          "file if you know it is from this build, or --only symbols." % (build.path.name, why, found))
    plan.mapping_path = loose[0]
    plan.mapping_line = "%s (UNVERIFIED: %s; allowed by --allow-unverified-mapping)" % (loose[0].name, why)


def select_symbols(plan, scan, direct, kind, args, build):
    note = ""
    build_ids = build.lib_ids() if build else {}
    if args.symbols:
        chosen = Path(args.symbols).resolve()
        if not chosen.exists() or classify(chosen) not in ("symbols", "dir"):
            raise NotFound("--symbols %s is not an existing .zip, .so or folder" % chosen)
    elif kind == "symbols":
        chosen = direct
    elif kind == "dir" and holds_native_libs(scan.folder):
        chosen = scan.folder
    elif build_ids and scan.symbol_zips:
        ids = {p: il2cpp_ids(p, SYMBOLS_LIB) for p in scan.symbol_zips}
        matching = [p for p, found in ids.items() if found and same_binaries(build_ids, found)]
        unreadable = [p for p, found in ids.items() if not found]
        if matching:
            chosen = max(matching, key=lambda p: (p.stat().st_mtime, p.name))
        elif len(unreadable) == 1:
            chosen = unreadable[0]
        elif unreadable:
            raise NeedsChoice("Several symbol archives in %s have no readable build id; pass --symbols <path>:%s"
                              % (scan.folder, listing(unreadable)))
        else:
            raise NeedsChoice("No symbol archive in %s belongs to %s (%s):%s\nRebuild with debug symbols on, or pass --only mapping."
                              % (scan.folder, build.path.name, describe_ids(build_ids),
                                 listing("%s (%s)" % (p.name, describe_ids(found)) for p, found in ids.items())))
    elif len(scan.symbol_zips) == 1:
        chosen = scan.symbol_zips[0]
    elif len(scan.symbol_zips) > 1:
        raise NeedsChoice("Several symbol archives in %s; pass the path of the one you mean (or --symbols <path>):%s"
                          % (scan.folder, listing(scan.symbol_zips)))
    else:
        return
    if build_ids and chosen.is_file() and chosen.suffix.lower() == ".zip":
        found = il2cpp_ids(chosen, SYMBOLS_LIB)
        if not found:
            note = "  UNVERIFIED: no readable libil2cpp.so build id in the archive"
        elif same_binaries(build_ids, found):
            note = "  build id match with %s: %s" % (build.path.name, describe_ids(found))
        else:
            raise NeedsChoice("%s holds symbols of another build (%s); %s has %s"
                              % (chosen.name, describe_ids(found), build.path.name, describe_ids(build_ids)))
    plan.symbols = [chosen]
    size = " (%.1f MB)" % (chosen.stat().st_size / 1e6) if chosen.is_file() else " (folder of native libraries)"
    plan.symbols_line = chosen.name + size + note


def nothing_here(folder):
    nested = []
    for child in sorted(p for p in folder.iterdir() if p.is_dir()):
        inner = Scan(child)
        nested += inner.android() + inner.ios()
    if nested:
        raise NeedsChoice("%s holds no build, mapping or symbol file itself. Pass one version folder or one file:%s"
                          % (folder, listing(nested)))
    raise NotFound("No symbol file or mapping file in %s. Nothing uploaded." % folder)


def resolve(args, system):
    source = Path(args.path).resolve()
    if not source.exists():
        raise NotFound("%s does not exist" % source)
    kind = classify(source)
    if kind is None:
        raise NotFound("%s is not a folder, .aab, .apk, mapping .txt, symbols .zip, .so or dSYM" % source)
    direct = None if kind == "dir" else source
    folder = source if kind == "dir" else source.parent
    scan = Scan(folder)
    native_dir = kind == "dir" and holds_native_libs(folder)
    if kind == "dir":
        if not scan.android() and not scan.ios() and not native_dir and not args.symbols:
            nothing_here(folder)
        if scan.ios() and (scan.android() or native_dir):
            raise NeedsChoice("%s holds both Android and iOS artifacts; pass the path of one file:%s"
                              % (folder, listing(scan.android() + scan.ios())))
    project = find_project(folder, args.project)
    plan = Plan(source)

    if kind == "dsym" or (kind == "dir" and scan.ios()):
        resolve_ios(plan, args, system, scan, direct, project)
        return plan, None

    tools = Tools(system, args, project)
    want_mapping = args.only != "symbols"
    build = select_build(scan, direct, kind, tools, want_mapping)
    if want_mapping:
        select_mapping(plan, scan, direct, kind, build, args.allow_unverified_mapping)
    else:
        plan.mapping_line = "skipped (--only symbols)"
    if args.only == "mapping":
        plan.symbols_line = "skipped (--only mapping)"
    else:
        select_symbols(plan, scan, direct, kind, args, build)
    if not plan.mapping_path and not plan.symbols:
        detail = " %s embeds no mapping." % build.path.name if build else ""
        raise NotFound("No symbol file or mapping file in %s%s.%s Nothing uploaded."
                       % (folder, "" if not args.only else " for --only " + args.only, detail))

    plan.build = build
    package = build.package() if build else args.package
    if build and args.package and args.package != package:
        raise NeedsChoice("--package %s differs from the package of %s (%s)" % (args.package, build.path.name, package))
    files = config_files("google-services.json", folder, project, args.app_config)
    plan.app_id, client_package, config = android_app_id(files, package)
    plan.app_detail = "package %s, from %s" % (client_package, config)
    if plan.mapping_path:
        plan.id_name, plan.build_id = build.usable_build_id()
        for other in scan.aabs + scan.apks:
            if other != build.path:
                plan.notes.append(not_covered(other, tools))
    return plan, tools


def not_covered(path, tools):
    try:
        _, value = Build(path, tools).build_id()
    except Halt:
        value = None
    detail = " (build id %s)" % value if value else ""
    return "Not covered: %s is another build%s. Its mapping needs its own upload: run again with its path." % (path.name, detail)


def resolve_ios(plan, args, system, scan, direct, project):
    plan.platform = "iOS"
    plan.mapping_line = "not used on iOS"
    if args.only == "mapping":
        raise NotFound("iOS has no mapping file; only dSYMs are uploaded.")
    if direct:
        plan.symbols = [direct]
    elif scan.dsyms:
        plan.symbols = list(scan.dsyms)
    elif len(scan.dsym_zips) == 1:
        plan.symbols = list(scan.dsym_zips)
    else:
        raise NeedsChoice("Several dSYM archives in %s; pass the path of the one you mean:%s" % (scan.folder, listing(scan.dsym_zips)))
    plan.symbols_line = ", ".join(p.name for p in plan.symbols)
    files = config_files("GoogleService-Info.plist", scan.folder, project, args.app_config)
    plan.app_id, bundle, plan.plist = ios_app_id(files, args.package)
    plan.app_detail = "bundle %s, from %s" % (bundle, plan.plist)


def ios_tool(args, system, plan, project):
    if system.platform != "darwin":
        raise ToolMissing("dSYM upload uses Firebase's upload-symbols binary, which runs on macOS only. Run this on the Mac.")
    candidates = []
    if args.upload_symbols:
        candidates.append(args.upload_symbols)
    else:
        if system.which("upload-symbols"):
            candidates.append(system.which("upload-symbols"))
        roots = [plan.plist.parent] + ([project] if project else [])
        candidates += [str(r / "Pods" / "FirebaseCrashlytics" / "upload-symbols") for r in roots]
    for path in candidates:
        if os.path.isfile(path):
            return path
    raise ToolMissing("Firebase's upload-symbols binary was not found (PATH, Pods/FirebaseCrashlytics/). Pass --upload-symbols <path>.")


def firebase_base(system, dry_run):
    firebase = system.which("firebase")
    if firebase:
        return [firebase]
    npx = system.which("npx")
    if npx:
        return [npx, "-y", FIREBASE_TOOLS]
    if dry_run:
        return ["firebase"]
    raise ToolMissing("No firebase CLI and no npx on PATH. Install firebase-tools 15.x or Node.js (for npx -y %s)." % FIREBASE_TOOLS)


def check_cmd_shim(argv):
    if Path(argv[0]).suffix.lower() not in (".cmd", ".bat"):
        return
    for arg in argv:
        if CMD_METACHARACTERS.search(arg):
            raise ToolMissing("%s is a batch shim, so cmd.exe would interpret a character in this argument:\n  %s\n"
                              "Rename the file or folder so it has none of & | < > ^ %% ! \" and run again." % (argv[0], arg))


def commands_for(plan, args, system, work):
    """[(label, argv)] in upload order. `work` is the temp folder, or a placeholder for a dry run."""
    commands = []
    if plan.platform == "iOS":
        tool = args.ios_tool
        return [("dSYM %s" % p.name, [tool, "-gsp", str(plan.plist), "-p", "ios", str(p)]) for p in plan.symbols]
    base = firebase_base(system, args.dry_run)
    app = "--app=" + plan.app_id
    if plan.mapping_path:
        commands.append(("mapping", base + ["crashlytics:mappingfile:upload", app,
                                            "--resource-file=" + os.path.join(work, "resource.xml"), os.path.join(work, "mapping.txt")]))
    for path in plan.symbols:
        commands.append(("symbols", base + ["crashlytics:symbols:upload", app, str(path)]))
    return commands


def upload_id(plan):
    # The upload endpoint answers 400 to a dashed UUID.
    return plan.build_id.replace("-", "")


def resource_xml(plan):
    # Both values passed ID_SHAPE or come from ID_NAMES, so nothing here needs escaping.
    names = dict.fromkeys((FIREBASE_ID_NAME, plan.id_name))
    rows = "".join('  <string name="%s" translatable="false">%s</string>\n' % (n, upload_id(plan)) for n in names)
    return '<?xml version="1.0" encoding="utf-8"?>\n<resources>\n%s</resources>\n' % rows


def stage_mapping(plan, work):
    target = Path(work) / "mapping.txt"
    if plan.mapping_embedded:
        with open_zip(plan.mapping_path) as z, z.open(EMBEDDED_MAP) as source, open(target, "wb") as out:
            shutil.copyfileobj(source, out, CHUNK)
    else:
        shutil.copyfile(plan.mapping_path, target)
    (Path(work) / "resource.xml").write_text(resource_xml(plan), encoding="utf-8")


def render(plan, commands, system, dry_run):
    system.say("Crashlytics upload plan" + (" (dry run: nothing is sent)" if dry_run else ""))
    system.say("Input:     %s" % plan.source)
    system.say("Platform:  %s" % plan.platform)
    system.say("App id:    %s  (%s)" % (plan.app_id, plan.app_detail))
    if plan.build:
        system.say("Build:     %s" % plan.build.path.name)
    if plan.build_id:
        system.say("Build id:  %s  (string/%s, read from %s)" % (plan.build_id, plan.id_name, plan.build.path.name))
    system.say("Mapping:   %s" % plan.mapping_line)
    system.say("Symbols:   %s" % plan.symbols_line)
    if plan.notes:
        system.say("Notes:")
        for note in plan.notes:
            system.say("  - " + note)
    system.say("Commands:")
    for number, (_, argv) in enumerate(commands, 1):
        system.say("  %d. %s" % (number, subprocess.list2cmdline(argv)))
    if plan.mapping_path:
        source = "%s from %s" % (EMBEDDED_MAP, plan.build.path.name) if plan.mapping_embedded else str(plan.mapping_path)
        system.say("  temp files, deleted afterwards:")
        system.say("    mapping.txt  = %s" % source)
        names = dict.fromkeys((FIREBASE_ID_NAME, plan.id_name))
        system.say("    resource.xml = %s" % "; ".join("%s=%s" % (n, upload_id(plan)) for n in names))


def child_env(system, java):
    env = dict(system.environ)
    java_bin = Path(java).resolve().parent
    path_key = system.env_key("PATH")
    env[path_key] = str(java_bin) + os.pathsep + env.get(path_key, "")
    env[system.env_key("JAVA_HOME")] = str(java_bin.parent)
    return env


def execute(plan, args, system, tools):
    env = child_env(system, tools.java()) if tools else None
    work = tempfile.mkdtemp(prefix="crashlytics-upload-")
    results, output = [], []
    try:
        commands = commands_for(plan, args, system, work)
        # Every command is checked before the first one runs: a refusal must not leave half an upload behind.
        for _, argv in commands:
            check_cmd_shim(argv)
        if plan.mapping_path:
            stage_mapping(plan, work)
        for label, argv in commands:
            system.say("\n[%s] uploading..." % label)
            try:
                rc, out = system.run(argv, env=env, cwd=work, stream=True)
            except OSError as error:
                rc, out = -1, str(error)
                system.say("    " + out)
            output.append(out)
            results.append((label, rc))
    finally:
        shutil.rmtree(work, ignore_errors=True)
    system.say("\nResult:")
    for label, rc in results:
        system.say("  %s: %s" % (label, "uploaded" if rc == 0 else "FAILED (exit %s)" % rc))
    if all(rc == 0 for _, rc in results):
        return EXIT_OK
    if AUTH_FAILURE.search("".join(output)):
        system.say("The Firebase CLI is not logged in or its login expired. Run: firebase login --reauth")
    return EXIT_UPLOAD


def parse(argv):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("path", help="folder, or a .aab, .apk, mapping .txt, symbols .zip, .so or dSYM inside it")
    parser.add_argument("--dry-run", action="store_true", help="print the plan and the commands; upload nothing")
    parser.add_argument("--only", choices=("mapping", "symbols"), help="handle one of the two artifacts")
    parser.add_argument("--symbols", help="symbols .zip, .so or folder to use instead of the discovered one")
    parser.add_argument("--app-config", help="google-services.json or GoogleService-Info.plist to take the app id from")
    parser.add_argument("--project", help="Unity project root whose Assets/ is searched for the app config")
    parser.add_argument("--package", help="application id (Android) or bundle id (iOS) to match in the app config")
    parser.add_argument("--allow-unverified-mapping", action="store_true",
                        help="upload a mapping the build cannot confirm; never overrides a proven mismatch")
    parser.add_argument("--java", help="java executable")
    parser.add_argument("--bundletool", help="bundletool .jar")
    parser.add_argument("--aapt2", help="aapt2 executable")
    parser.add_argument("--upload-symbols", help="Firebase's upload-symbols binary (iOS, macOS only)")
    return parser.parse_args(argv)


def main(argv=None, system=None):
    system = system or System()
    args = parse(argv)
    try:
        plan, tools = resolve(args, system)
        if plan.platform == "iOS":
            project = find_project(plan.source.parent, args.project)
            if args.dry_run:
                args.ios_tool = "upload-symbols"
                if system.platform == "darwin":
                    args.ios_tool = ios_tool(args, system, plan, project)
            else:
                args.ios_tool = ios_tool(args, system, plan, project)
        elif not args.dry_run:
            tools.java()
            firebase_base(system, dry_run=False)
        placeholder = "<temp>"
        render(plan, commands_for(plan, args, system, placeholder), system, args.dry_run)
        if args.dry_run:
            return EXIT_OK
        return execute(plan, args, system, tools)
    except Halt as halt:
        system.say("%s: %s" % (halt.label, halt))
        return halt.code


if __name__ == "__main__":
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure"):
            stream.reconfigure(errors="replace")
    sys.exit(main())
