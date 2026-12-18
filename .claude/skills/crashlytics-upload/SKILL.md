---
name: crashlytics-upload
description: "Upload symbols and the R8 mapping of a build to Crashlytics. Use only when the main GD types /crashlytics-upload."
argument-hint: "<folder, or a .aab/.apk/mapping/symbols/dSYM path>"
disable-model-invocation: true
allowed-tools: PowerShell, Bash, Read, AskUserQuestion
---

# /crashlytics-upload <path>

- **Never unasked:** runs only on the main GD's typed command. No route, agent, hook or other skill starts it or its script without `--dry-run`.
- **Scope:** this path only. No edits to the game project, no crash fixes, no other Firebase command.

## Scripts
- **[crashlytics_upload.py](scripts/crashlytics_upload.py):** run `python3 -I "${CLAUDE_SKILL_DIR}/scripts/crashlytics_upload.py" "<path>" --dry-run` → the plan; without `--dry-run` → the upload.

## Steps
1. **Plan:** run with `--dry-run`. It resolves and prints app id, build id, files and commands, and sends nothing.
2. **Show:** give the main GD the app id, build id, mapping, symbols and every note, `Not covered` lines included.
3. **Upload:** exit 0 → run the same arguments without `--dry-run`; the typed command is the authorisation. Large symbol zips take minutes: allow a long timeout.
4. **Report:** the `Result:` lines per artifact, and which of mapping or symbols was not found.

## Exit codes
| Exit | Meaning | Do |
|---|---|---|
| 0 | Plan ready, or everything uploaded | Continue |
| 1 | Nothing found, or no app config | Report the message and stop; do not search elsewhere |
| 2 | Wrong arguments | Fix the command line |
| 3 | Ambiguous or unmatched | `AskUserQuestion` with the listed choices, then dry-run again; never pick for the main GD |
| 4 | Missing tool, wrong host, unsafe path | Report the message and stop |
| 5 | An upload failed | Report it; on a login hint the main GD runs `firebase login --reauth` |

## What it looks for
- **Where:** the given folder, or the folder of the given file. Never sibling version folders; a parent of version folders is listed, not searched.
- **Build:** the single `.aab`, else the single `.apk`. An APK and an AAB of one version have different build ids: each needs its own run.
- **Mapping of an `.aab`:** always the one embedded in the bundle, with the build id read from that bundle.
- **Mapping of an `.apk`:** a `*mapping*.txt` whose `pg_map_id` equals the id R8 wrote into the dex files.
- **Android symbols:** the `*symbols.zip` whose `libil2cpp.so` has the GNU build id of the build, on every ABI of the build; several matches → the newest. A zip of another build is refused. No readable id → the single such zip, printed as `UNVERIFIED`; a build without `libil2cpp.so` → the single zip. A given `.so` or folder of unstripped `.so` is not checked.
- **Given symbols zip:** selects the build it belongs to, the `.aab` first.
- **Mapping id:** uploaded without dashes; the endpoint answers 400 to a dashed UUID.
- **iOS:** `*.dSYM` or one `*.dSYM.zip`, through Firebase's `upload-symbols`, on macOS only.
- **App id:** `google-services.json` matched to the package, or `GoogleService-Info.plist`: the folder first, then `Assets/` of the enclosing Unity project.

## Options
| Flag | Use |
|---|---|
| `--only mapping` / `--only symbols` | One of the two artifacts |
| `--symbols <path>` | Choose between several symbol archives |
| `--app-config <path>` / `--project <root>` | App config outside the folder, or one of several |
| `--package <id>` | Application or bundle id to match when there is no build file |
| `--allow-unverified-mapping` | Only on the main GD's answer to an unverifiable APK pairing; a proven mismatch stays refused |
| `--java` / `--bundletool` / `--aapt2` / `--upload-symbols <path>` | A tool the script did not find |

## Unity post-build script
- **File:** [CrashlyticsSymbolUploader.cs](assets/CrashlyticsSymbolUploader.cs), self-contained and Editor-only. The main GD copies it by hand; this skill installs nothing.
- **Copy to:** any Editor folder of the game, e.g. `Assets/_Project/Editor/CrashlyticsSymbolUploader.cs`.
- **Prerequisites:** Unity 6, Android Build Support with its OpenJDK, the `firebase` CLI on PATH, `google-services.json` under `Assets/`, symbols zip generation enabled.
- **Automatic:** after a successful, non-development `.aab` build, in the background. It waits up to 20 minutes for the symbols zip of that build, matched by the same build id. A failed upload logs an error and does not fail the build. Development and batchmode builds upload nothing.
- **Menu:** `Tools > Crashlytics` has the on/off toggle and `Upload Existing AAB...`.
