// Uploads the R8 mapping and the native symbols of an Android App Bundle to Firebase Crashlytics.
//
// Install: copy this one file into any Editor folder of a Unity 6 project, e.g. Assets/_Project/Editor/.
// Needs: Android Build Support (its OpenJDK and bundletool are used), the `firebase` CLI on PATH, and
// google-services.json somewhere under Assets/. Symbols also need Unity to write a *.symbols.zip next to the .aab.
//
// Automatic: after a successful, non-development Android build whose output is .aab. The symbols zip is matched to the .aab by
// the GNU build id of libil2cpp.so and waited for, because Unity writes it after the .aab.
// Turn off: Tools > Crashlytics > Auto Upload After AAB Build.
// Manual: Tools > Crashlytics > Upload Existing AAB...
// Batchmode (-batchmode): no automatic upload. A -quit build leaves no Editor loop to run it from, so it logs one
// line and does nothing; upload from a separate CI step.
#if UNITY_EDITOR
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using UnityEditor;
using UnityEditor.Build;
using UnityEditor.Build.Reporting;
using UnityEngine;
using Debug = UnityEngine.Debug;

namespace CrashlyticsSymbolUpload
{
    public sealed class CrashlyticsSymbolUploader : IPreprocessBuildWithReport, IPostprocessBuildWithReport
    {
        private const string LogPrefix = "[Crashlytics upload] ";
        private const string MenuRoot = "Tools/Crashlytics/";
        private const string AutoMenu = MenuRoot + "Auto Upload After AAB Build";
        private const string ManualMenu = MenuRoot + "Upload Existing AAB...";
        private const string KeyPrefix = "CrashlyticsSymbolUploader.";
        private const string PendingKey = KeyPrefix + "PendingAab";
        private const string ManualKey = KeyPrefix + "Manual";
        private const string BuildStartKey = KeyPrefix + "BuildStartUtcTicks";
        private const string AttemptsKey = KeyPrefix + "Attempts";
        private const string AabExtension = ".aab";

        // Caps how many times one upload is started.
        // A script reload kills a running upload, which then starts over and could loop.
        private const int MaxAttempts = 3;
        private const double ReportTimeoutSeconds = 60d;

        private static Task<string> s_task;
        private static string s_taskAab;
        private static double s_reportWaitStart = -1d;

        public int callbackOrder => int.MaxValue;

        private static string EnabledKey => KeyPrefix + "Enabled." + PlayerSettings.productGUID;

        public void OnPreprocessBuild(BuildReport report)
        {
            if (report.summary.platform != BuildTarget.Android)
                return;
            SessionState.SetString(BuildStartKey, DateTime.UtcNow.Ticks.ToString(CultureInfo.InvariantCulture));
        }

        /// <summary>Queues the built .aab for upload and returns at once.</summary>
        /// <remarks>The report's result is not final here and Unity has not written the symbols zip yet, so the work
        /// starts from EditorApplication.update after the build pipeline has returned.</remarks>
        public void OnPostprocessBuild(BuildReport report)
        {
            string output = report.summary.outputPath;
            if (report.summary.platform != BuildTarget.Android || !IsAab(output))
                return;
            if (!EditorPrefs.GetBool(EnabledKey, true))
            {
                Debug.Log(LogPrefix + "auto upload is off (" + AutoMenu + ").");
                return;
            }
            if ((report.summary.options & BuildOptions.Development) != 0)
            {
                Debug.Log(LogPrefix + "development build: nothing is uploaded automatically. Use " + ManualMenu);
                return;
            }
            if (Application.isBatchMode)
            {
                Debug.Log(LogPrefix + "batchmode build: nothing is uploaded automatically. Upload " + output + " from a separate step.");
                return;
            }
            Queue(output, false);
        }

        [InitializeOnLoadMethod]
        private static void OnEditorLoaded()
        {
            AssemblyReloadEvents.beforeAssemblyReload -= OnBeforeAssemblyReload;
            AssemblyReloadEvents.beforeAssemblyReload += OnBeforeAssemblyReload;
            // Resumes a job queued or interrupted before the domain reload.
            // SessionState survives the reload, the update subscription does not.
            if (!Application.isBatchMode && SessionState.GetString(PendingKey, string.Empty).Length > 0)
                Arm();
        }

        private static void OnBeforeAssemblyReload()
        {
            Worker.KillRunningProcess();
        }

        [MenuItem(AutoMenu)]
        private static void ToggleAutoUpload()
        {
            EditorPrefs.SetBool(EnabledKey, !EditorPrefs.GetBool(EnabledKey, true));
        }

        [MenuItem(AutoMenu, true)]
        private static bool ValidateToggleAutoUpload()
        {
            Menu.SetChecked(AutoMenu, EditorPrefs.GetBool(EnabledKey, true));
            return true;
        }

        [MenuItem(ManualMenu)]
        private static void UploadExistingAab()
        {
            string path = EditorUtility.OpenFilePanel("Android App Bundle to upload symbols and mapping for", string.Empty, "aab");
            if (path.Length > 0)
                Queue(path, true);
        }

        [MenuItem(ManualMenu, true)]
        private static bool ValidateUploadExistingAab()
        {
            return s_task is null;
        }

        private static bool IsAab(string path)
        {
            return !string.IsNullOrEmpty(path) && path.EndsWith(AabExtension, StringComparison.OrdinalIgnoreCase);
        }

        private static void Queue(string aabPath, bool isManual)
        {
            SessionState.SetString(PendingKey, Path.GetFullPath(aabPath));
            SessionState.SetBool(ManualKey, isManual);
            SessionState.SetInt(AttemptsKey, 0);
            s_reportWaitStart = -1d;
            Arm();
        }

        private static void Arm()
        {
            EditorApplication.update -= OnEditorUpdate;
            EditorApplication.update += OnEditorUpdate;
        }

        private static void Disarm()
        {
            SessionState.EraseString(PendingKey);
            SessionState.EraseBool(ManualKey);
            SessionState.EraseInt(AttemptsKey);
            s_reportWaitStart = -1d;
            EditorApplication.update -= OnEditorUpdate;
        }

        private static void OnEditorUpdate()
        {
            if (s_task is not null)
            {
                if (s_task.IsCompleted)
                    Finish();
                return;
            }
            if (BuildPipeline.isBuildingPlayer || EditorApplication.isCompiling || EditorApplication.isUpdating)
                return;

            string aab = SessionState.GetString(PendingKey, string.Empty);
            if (aab.Length == 0)
            {
                Disarm();
                return;
            }
            bool isManual = SessionState.GetBool(ManualKey, false);
            if (!isManual && !IsBuildFinished(aab))
                return;

            int attempt = SessionState.GetInt(AttemptsKey, 0) + 1;
            if (attempt > MaxAttempts)
            {
                Debug.LogError(LogPrefix + "gave up after " + MaxAttempts + " interrupted attempts. Run " + ManualMenu);
                Disarm();
                return;
            }
            SessionState.SetInt(AttemptsKey, attempt);

            // Copies the Unity values the upload needs into the worker.
            // These APIs are main-thread only and the worker runs on a pool thread.
            Worker worker = new Worker
            {
                AabPath = aab,
                AssetsPath = Application.dataPath,
                ApplicationId = PlayerSettings.GetApplicationIdentifier(NamedBuildTarget.Android),
                AndroidPlayerPath = BuildPipeline.GetPlaybackEngineDirectory(BuildTarget.Android, BuildOptions.None),
                SymbolsNotBeforeUtc = isManual ? DateTime.MinValue : BuildStartUtc(),
            };
            Debug.Log(LogPrefix + "started for " + Path.GetFileName(aab) + ". The Editor stays usable.");
            s_taskAab = aab;
            s_task = Task.Run(worker.Run);
        }

        /// <summary>True once the latest build report says this .aab succeeded; drops the job otherwise.</summary>
        /// <remarks>Only the finished report tells a successful build from one that failed after postprocessing.</remarks>
        private static bool IsBuildFinished(string aab)
        {
            BuildReport report = BuildReport.GetLatestReport();
            bool isThisBuild = report && report.summary.platform == BuildTarget.Android
                && IsAab(report.summary.outputPath)
                && string.Equals(Path.GetFullPath(report.summary.outputPath), aab, StringComparison.OrdinalIgnoreCase);
            if (isThisBuild)
            {
                BuildResult result = report.summary.result;
                if (result == BuildResult.Succeeded && File.Exists(aab))
                    return true;
                if (result == BuildResult.Failed || result == BuildResult.Cancelled)
                {
                    Debug.Log(LogPrefix + "the build did not succeed (" + result + "); nothing uploaded.");
                    Disarm();
                    return false;
                }
            }
            if (s_reportWaitStart < 0d)
                s_reportWaitStart = EditorApplication.timeSinceStartup;
            if (EditorApplication.timeSinceStartup - s_reportWaitStart > ReportTimeoutSeconds)
            {
                Debug.LogWarning(LogPrefix + "no successful build report appeared for " + aab + "; nothing uploaded. Run " + ManualMenu);
                Disarm();
            }
            return false;
        }

        private static DateTime BuildStartUtc()
        {
            string stored = SessionState.GetString(BuildStartKey, string.Empty);
            // Falls back to a time no file can reach.
            // Without a start time no zip can be attributed to this build, so none may be picked.
            return long.TryParse(stored, NumberStyles.None, CultureInfo.InvariantCulture, out long ticks)
                ? new DateTime(ticks, DateTimeKind.Utc)
                : DateTime.MaxValue;
        }

        private static void Finish()
        {
            Task<string> task = s_task;
            s_task = null;
            if (task.IsFaulted)
                Debug.LogError(LogPrefix + "failed (the build itself is not affected):\n" + task.Exception.GetBaseException().Message);
            else if (task.IsCanceled)
                Debug.LogWarning(LogPrefix + "cancelled.");
            else
                Debug.Log(LogPrefix + task.Result);

            // Clears the job only if it is still the one that just ran.
            // Another build may have queued its own .aab during the upload.
            if (string.Equals(SessionState.GetString(PendingKey, string.Empty), s_taskAab, StringComparison.OrdinalIgnoreCase))
                Disarm();
        }

        /// <summary>Reads one .aab and uploads its mapping and native symbols.</summary>
        /// <remarks>Runs on a pool thread so the Editor stays responsive; of the Unity API it may call only Debug.Log and
        /// JsonUtility, which are thread-safe.</remarks>
        private sealed class Worker
        {
            private const string EmbeddedMapEntry = "BUNDLE-METADATA/com.android.tools.build.obfuscation/proguard.map";
            // Resource name written into --resource-file for every build.
            // The Firebase CLI reads only this name, whatever name the build compiled.
            private const string FirebaseIdName = "com.google.firebase.crashlytics.mapping_file_id";
            private const string LegacyIdName = "com.crashlytics.android.build_id";
            private const string ServicesFileName = "google-services.json";
            private const string SymbolsPattern = "*.symbols.zip";
            private const string BundletoolPattern = "bundletool-all-*.jar";
            private const string PathVariable = "PATH";
            private const string JavaHomeVariable = "JAVA_HOME";
            private const int OutputTailLength = 2000;
            private const int ElfHeadLength = 1 << 20;
            private const int SymbolsPollMilliseconds = 5000;
            private static readonly TimeSpan s_symbolsTimeout = TimeSpan.FromMinutes(20);
            private static readonly Regex s_buildLib = new Regex("^base/lib/(?<abi>[^/]+)/libil2cpp\\.so$");
            private static readonly Regex s_symbolsLib = new Regex("^(?<abi>[^/]+)/libil2cpp(\\.sym)?\\.so(\\.dbg|\\.sym)?$");
            private static volatile bool s_isReloading;

            private static readonly string[] s_idNames = { FirebaseIdName, LegacyIdName };
            private static readonly Regex s_idShape = new Regex("^[0-9a-fA-F][0-9a-fA-F-]{15,63}$");
            private static readonly Regex s_appIdShape = new Regex("^[0-9]+:[0-9]+:android:[0-9a-fA-F]+$");
            private static readonly Regex s_resourceValue = new Regex("\\(default\\) - \\[STR\\] \"(.*)\"");
            private static readonly char[] s_cmdMetacharacters = { '&', '|', '<', '>', '^', '%', '!', '"', '\r', '\n' };
            private static readonly string[] s_macToolFolders = { "/opt/homebrew/bin", "/usr/local/bin" };
            private static readonly object s_processLock = new object();
            private static Process s_process;

            private static bool IsWindows => Path.DirectorySeparatorChar == '\\';

            public string AabPath { get; set; }
            public string AssetsPath { get; set; }
            public string ApplicationId { get; set; }
            public string AndroidPlayerPath { get; set; }
            public DateTime SymbolsNotBeforeUtc { get; set; }

            private string _java;
            private string _bundletool;

            public static void KillRunningProcess()
            {
                s_isReloading = true;
                lock (s_processLock)
                {
                    if (s_process is null)
                        return;
                    try
                    {
                        s_process.Kill();
                    }
                    catch (InvalidOperationException)
                    {
                        // Nothing left to stop.
                        // The process exited between the null check and the kill.
                    }
                    catch (Win32Exception exception)
                    {
                        Debug.LogWarning(LogPrefix + "could not stop the running upload: " + exception.Message);
                    }
                }
            }

            public string Run()
            {
                _java = FindJava();
                _bundletool = FindBundletool();
                string firebase = FindOnPath("firebase");
                if (firebase is null)
                    throw new UploadException("the `firebase` CLI is not on PATH. Install firebase-tools, then restart Unity.");

                string package = Bundletool("dump", "manifest", "--bundle=" + AabPath, "--xpath=/manifest/@package").Trim();
                if (package != ApplicationId)
                    throw new UploadException("the package of the .aab (" + package + ") is not this project's application id (" + ApplicationId + ").");
                string appId = FindAppId();

                string work = Path.Combine(Path.GetTempPath(), "crashlytics-upload-" + Guid.NewGuid().ToString("N"));
                Directory.CreateDirectory(work);
                try
                {
                    List<string> done = new List<string>();
                    List<string> failed = new List<string>();
                    UploadMapping(firebase, appId, work, done, failed);
                    UploadSymbols(firebase, appId, work, done, failed);
                    if (failed.Count > 0)
                        throw new UploadException(string.Join("\n", failed) + (done.Count > 0 ? "\nUploaded: " + string.Join(", ", done) : string.Empty));
                    if (done.Count == 0)
                        throw new UploadException("no embedded mapping in the .aab and no symbols zip for it: nothing uploaded.");
                    return "uploaded " + string.Join(" and ", done) + " to " + appId + ".";
                }
                finally
                {
                    DeleteFolder(work);
                }
            }

            private void UploadMapping(string firebase, string appId, string work, List<string> done, List<string> failed)
            {
                string mapping = Path.Combine(work, "mapping.txt");
                using (FileStream file = File.OpenRead(AabPath))
                using (ZipArchive archive = new ZipArchive(file, ZipArchiveMode.Read))
                {
                    // Takes the mapping embedded in the bundle.
                    // A loose mapping.txt on disk may come from another build.
                    ZipArchiveEntry entry = archive.GetEntry(EmbeddedMapEntry);
                    if (entry is null)
                    {
                        Debug.Log(LogPrefix + "the .aab embeds no mapping (minification is off); skipping the mapping.");
                        return;
                    }
                    using (Stream source = entry.Open())
                    using (FileStream target = File.Create(mapping))
                        source.CopyTo(target);
                }

                // Reads the build id from the same bundle as the mapping.
                // An APK of the same version has a different id, and a wrong id uploads fine but deobfuscates nothing.
                string idName = null;
                string id = null;
                foreach (string name in s_idNames)
                {
                    Match match = s_resourceValue.Match(Bundletool("dump", "resources", "--bundle=" + AabPath, "--resource=string/" + name, "--values"));
                    if (match.Success)
                    {
                        idName = name;
                        id = match.Groups[1].Value;
                        break;
                    }
                }
                if (id is null || !s_idShape.IsMatch(id) || id.All(c => c == '0' || c == '-'))
                {
                    failed.Add("mapping: the .aab has no usable Crashlytics build id resource, so the mapping was not uploaded.");
                    return;
                }

                string resourceFile = Path.Combine(work, "resource.xml");
                StringBuilder xml = new StringBuilder("<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<resources>\n");
                // The upload endpoint answers 400 to a dashed UUID.
                string uploadId = id.Replace("-", string.Empty);
                foreach (string name in new[] { FirebaseIdName, idName }.Distinct())
                    xml.Append("  <string name=\"").Append(name).Append("\" translatable=\"false\">").Append(uploadId).Append("</string>\n");
                xml.Append("</resources>\n");
                File.WriteAllText(resourceFile, xml.ToString(), new UTF8Encoding(false));

                Debug.Log(LogPrefix + "uploading the mapping for build id " + id + "...");
                Firebase(firebase, work, "mapping", done, failed,
                    "crashlytics:mappingfile:upload", "--app=" + appId, "--resource-file=" + resourceFile, mapping);
            }

            private void UploadSymbols(string firebase, string appId, string work, List<string> done, List<string> failed)
            {
                string zip;
                try
                {
                    zip = WaitForSymbolsZip();
                }
                catch (UploadException exception)
                {
                    failed.Add("symbols: " + exception.Message);
                    return;
                }
                if (zip is null)
                {
                    Debug.LogWarning(LogPrefix + "no " + SymbolsPattern + " for this build in " + Path.GetDirectoryName(AabPath) + "; skipping native symbols.");
                    return;
                }
                Debug.Log(LogPrefix + "uploading native symbols from " + Path.GetFileName(zip) + " (this can take several minutes)...");
                Firebase(firebase, work, "symbols", done, failed, "crashlytics:symbols:upload", "--app=" + appId, zip);
            }

            // Polls after a build and looks once for a manual upload.
            // Unity writes the symbols zip after the .aab, and a rebuild leaves the previous zip in place until then.
            private string WaitForSymbolsZip()
            {
                Dictionary<string, string> wanted = ReadIl2CppBuildIds(AabPath, s_buildLib);
                bool isAfterBuild = SymbolsNotBeforeUtc != DateTime.MinValue;
                DateTime deadline = DateTime.UtcNow + (isAfterBuild ? s_symbolsTimeout : TimeSpan.Zero);
                bool hasAnnounced = false;
                while (true)
                {
                    string zip = FindSymbolsZip(wanted, out string refusal);
                    if (zip is not null)
                        return zip;
                    if (DateTime.UtcNow >= deadline || s_isReloading)
                        return refusal is null ? null : throw new UploadException(refusal);
                    if (!hasAnnounced)
                        Debug.Log(LogPrefix + "waiting for Unity to write the symbols zip of this build...");
                    hasAnnounced = true;
                    Thread.Sleep(SymbolsPollMilliseconds);
                }
            }

            // Returns the archive whose libil2cpp.so is the one in the .aab.
            // An archive of another build uploads fine and symbolicates nothing, so it is never picked.
            private string FindSymbolsZip(Dictionary<string, string> wanted, out string refusal)
            {
                refusal = null;
                List<string> matching = new List<string>();
                List<string> foreign = new List<string>();
                List<string> unverifiable = new List<string>();
                foreach (string path in Directory.GetFiles(Path.GetDirectoryName(AabPath), SymbolsPattern))
                {
                    if (!IsCompleteZip(path))
                        continue;
                    Dictionary<string, string> found = ReadIl2CppBuildIds(path, s_symbolsLib);
                    if (wanted.Count > 0 && found.Count > 0)
                    {
                        bool isSame = wanted.All(pair => found.TryGetValue(pair.Key, out string id) && id == pair.Value);
                        (isSame ? matching : foreign).Add(path);
                    }
                    else if (File.GetLastWriteTimeUtc(path) >= SymbolsNotBeforeUtc)
                        unverifiable.Add(path);
                }

                if (matching.Count > 0)
                    return matching.OrderByDescending(File.GetLastWriteTimeUtc).First();
                if (unverifiable.Count == 1)
                    return unverifiable[0];
                if (unverifiable.Count > 1)
                    refusal = "several archives could belong to this build, none was uploaded:\n  " + string.Join("\n  ", unverifiable);
                else if (foreign.Count > 0)
                    refusal = "every " + SymbolsPattern + " next to the .aab is from another build (libil2cpp.so build id differs), none was uploaded:\n  " + string.Join("\n  ", foreign);
                return null;
            }

            private static bool IsCompleteZip(string path)
            {
                try
                {
                    using (FileStream file = File.OpenRead(path))
                    using (ZipArchive archive = new ZipArchive(file, ZipArchiveMode.Read))
                        return archive.Entries.Count > 0;
                }
                catch (Exception exception) when (exception is IOException || exception is InvalidDataException || exception is UnauthorizedAccessException)
                {
                    return false;
                }
            }

            /// <summary>ABI to GNU build id of libil2cpp.so. Empty when the file has none that can be read.</summary>
            private static Dictionary<string, string> ReadIl2CppBuildIds(string path, Regex entryName)
            {
                Dictionary<string, string> ids = new Dictionary<string, string>();
                try
                {
                    using (FileStream file = File.OpenRead(path))
                    using (ZipArchive archive = new ZipArchive(file, ZipArchiveMode.Read))
                    {
                        foreach (ZipArchiveEntry entry in archive.Entries)
                        {
                            Match match = entryName.Match(entry.FullName);
                            if (!match.Success || ids.ContainsKey(match.Groups["abi"].Value))
                                continue;
                            byte[] head = new byte[(int)Math.Min(entry.Length, ElfHeadLength)];
                            int length = 0;
                            using (Stream stream = entry.Open())
                            {
                                int read;
                                while (length < head.Length && (read = stream.Read(head, length, head.Length - length)) > 0)
                                    length += read;
                            }
                            string id = ReadElfBuildId(head, length);
                            if (id is not null)
                                ids[match.Groups["abi"].Value] = id;
                        }
                    }
                }
                catch (Exception exception) when (exception is IOException || exception is InvalidDataException || exception is UnauthorizedAccessException)
                {
                    ids.Clear();
                }
                return ids;
            }

            // Reads the GNU build id note.
            // The note sits next to the program headers, so the head of a 1 GB library is enough.
            private static string ReadElfBuildId(byte[] data, int length)
            {
                if (length < 64 || data[0] != 0x7F || data[1] != 'E' || data[2] != 'L' || data[3] != 'F' || data[5] != 1)
                    return null;
                bool is64 = data[4] == 2;
                long table = is64 ? BitConverter.ToInt64(data, 32) : BitConverter.ToUInt32(data, 28);
                int size = BitConverter.ToUInt16(data, is64 ? 54 : 42);
                int count = BitConverter.ToUInt16(data, is64 ? 56 : 44);
                for (int i = 0; i < count; i++)
                {
                    long header = table + ((long)i * size);
                    if (header < 0 || header + (is64 ? 40 : 20) > length)
                        return null;
                    int h = (int)header;
                    if (BitConverter.ToUInt32(data, h) != 4)
                        continue;
                    long at = is64 ? BitConverter.ToInt64(data, h + 8) : BitConverter.ToUInt32(data, h + 4);
                    long size64 = is64 ? BitConverter.ToInt64(data, h + 32) : BitConverter.ToUInt32(data, h + 16);
                    if (at < 0 || at > length || size64 < 0)
                        continue;
                    long end = Math.Min(at + Math.Min(size64, length), length);
                    while (at + 12 <= end)
                    {
                        int p = (int)at;
                        long namesz = BitConverter.ToUInt32(data, p);
                        long descsz = BitConverter.ToUInt32(data, p + 4);
                        uint type = BitConverter.ToUInt32(data, p + 8);
                        long desc = at + 12 + ((namesz + 3) & ~3L);
                        if (desc + descsz > length)
                            break;
                        if (type == 3 && namesz == 4 && descsz > 0 && data[p + 12] == 'G' && data[p + 13] == 'N' && data[p + 14] == 'U')
                            return BitConverter.ToString(data, (int)desc, (int)descsz).Replace("-", string.Empty).ToLowerInvariant();
                        at = desc + ((descsz + 3) & ~3L);
                    }
                }
                return null;
            }

            private void Firebase(string firebase, string work, string label, List<string> done, List<string> failed, params string[] arguments)
            {
                string extension = Path.GetExtension(firebase);
                bool isBatchShim = extension.Equals(".cmd", StringComparison.OrdinalIgnoreCase) || extension.Equals(".bat", StringComparison.OrdinalIgnoreCase);
                if (isBatchShim)
                {
                    string unsafeArgument = arguments.FirstOrDefault(argument => argument.IndexOfAny(s_cmdMetacharacters) >= 0);
                    if (unsafeArgument is not null)
                    {
                        failed.Add(label + ": firebase is a batch shim and cmd.exe would interpret a character in this path, rename it: " + unsafeArgument);
                        return;
                    }
                }

                int exitCode = Execute(firebase, work, arguments, out string output);
                if (exitCode == 0)
                {
                    done.Add(label);
                    return;
                }
                string tail = output.Length > OutputTailLength ? output.Substring(output.Length - OutputTailLength) : output;
                string hint = Regex.IsMatch(output, "firebase login|not logged in|failed to authenticate", RegexOptions.IgnoreCase)
                    ? "\nRun in a terminal: firebase login --reauth"
                    : string.Empty;
                failed.Add(label + ": firebase exited with code " + exitCode + "\n" + tail.Trim() + hint);
            }

            private string Bundletool(params string[] arguments)
            {
                string[] full = new[] { "-jar", _bundletool }.Concat(arguments).ToArray();
                int exitCode = Execute(_java, Path.GetTempPath(), full, out string output);
                if (exitCode != 0)
                    throw new UploadException("bundletool exited with code " + exitCode + ":\n" + output.Trim());
                return output;
            }

            private int Execute(string fileName, string workingDirectory, string[] arguments, out string output)
            {
                ProcessStartInfo info = new ProcessStartInfo
                {
                    FileName = fileName,
                    Arguments = string.Join(" ", arguments.Select(Quote)),
                    WorkingDirectory = workingDirectory,
                    UseShellExecute = false,
                    CreateNoWindow = true,
                    RedirectStandardInput = true,
                    RedirectStandardOutput = true,
                    RedirectStandardError = true,
                };
                if (_java is not null && Path.IsPathRooted(_java))
                {
                    // Puts the chosen JDK first on the child's PATH.
                    // The Firebase CLI runs `java` from PATH, which may be missing or too old.
                    string javaBin = Path.GetDirectoryName(_java);
                    info.EnvironmentVariables[PathVariable] = javaBin + Path.PathSeparator + SearchPath();
                    info.EnvironmentVariables[JavaHomeVariable] = Path.GetDirectoryName(javaBin);
                }

                StringBuilder text = new StringBuilder();
                using (Process process = new Process { StartInfo = info })
                {
                    void OnLine(object sender, DataReceivedEventArgs line)
                    {
                        if (line.Data is null)
                            return;
                        lock (text)
                            text.AppendLine(line.Data);
                    }

                    process.OutputDataReceived += OnLine;
                    process.ErrorDataReceived += OnLine;
                    try
                    {
                        process.Start();
                    }
                    catch (Win32Exception exception)
                    {
                        throw new UploadException("could not start " + fileName + ": " + exception.Message);
                    }
                    lock (s_processLock)
                        s_process = process;
                    try
                    {
                        // Closes stdin at once.
                        // A prompt from the CLI must fail instead of waiting forever.
                        process.StandardInput.Close();
                        process.BeginOutputReadLine();
                        process.BeginErrorReadLine();
                        process.WaitForExit();
                    }
                    finally
                    {
                        lock (s_processLock)
                            s_process = null;
                    }
                    lock (text)
                        output = text.ToString();
                    return process.ExitCode;
                }
            }

            // Escapes one argument by the Windows argv rules.
            // ProcessStartInfo takes a single string here, and Mono splits it by the same rules on macOS and Linux.
            private static string Quote(string argument)
            {
                if (argument.Length > 0 && argument.IndexOfAny(new[] { ' ', '\t', '"' }) < 0)
                    return argument;
                StringBuilder quoted = new StringBuilder("\"");
                int backslashes = 0;
                foreach (char c in argument)
                {
                    if (c == '\\')
                    {
                        backslashes++;
                        continue;
                    }
                    quoted.Append('\\', c == '"' ? (backslashes * 2) + 1 : backslashes);
                    quoted.Append(c);
                    backslashes = 0;
                }
                return quoted.Append('\\', backslashes * 2).Append('"').ToString();
            }

            private string FindAppId()
            {
                string[] files = Directory.GetFiles(AssetsPath, ServicesFileName, SearchOption.AllDirectories);
                if (files.Length == 0)
                    throw new UploadException("no " + ServicesFileName + " under " + AssetsPath);

                HashSet<string> ids = new HashSet<string>();
                foreach (string path in files)
                {
                    GoogleServices services;
                    try
                    {
                        services = JsonUtility.FromJson<GoogleServices>(File.ReadAllText(path));
                    }
                    catch (ArgumentException exception)
                    {
                        throw new UploadException("cannot read " + path + ": " + exception.Message);
                    }
                    foreach (Client client in services?.client ?? Array.Empty<Client>())
                    {
                        if (client.client_info?.android_client_info?.package_name == ApplicationId)
                            ids.Add(client.client_info.mobilesdk_app_id);
                    }
                }
                if (ids.Count == 0)
                    throw new UploadException("no client for " + ApplicationId + " in:\n  " + string.Join("\n  ", files));
                if (ids.Count > 1)
                    throw new UploadException("several Firebase app ids for " + ApplicationId + ", nothing uploaded:\n  " + string.Join("\n  ", ids));
                string id = ids.First();
                if (id is null || !s_appIdShape.IsMatch(id))
                    throw new UploadException("mobilesdk_app_id for " + ApplicationId + " is not a Firebase Android app id.");
                return id;
            }

            private string FindJava()
            {
                string name = IsWindows ? "java.exe" : "java";
                List<string> candidates = new List<string> { Path.Combine(AndroidPlayerPath, "OpenJDK", "bin", name) };
                string home = Environment.GetEnvironmentVariable(JavaHomeVariable);
                if (!string.IsNullOrEmpty(home))
                    candidates.Add(Path.Combine(home, "bin", name));
                return candidates.FirstOrDefault(File.Exists)
                    ?? FindOnPath("java")
                    ?? throw new UploadException("no Java found. Install the OpenJDK of Unity's Android Build Support.");
            }

            private string FindBundletool()
            {
                string tools = Path.Combine(AndroidPlayerPath, "Tools");
                string jar = Directory.Exists(tools)
                    ? Directory.GetFiles(tools, BundletoolPattern).OrderByDescending(path => path, StringComparer.Ordinal).FirstOrDefault()
                    : null;
                return jar ?? throw new UploadException("bundletool not found in " + tools + ". Install Unity's Android Build Support.");
            }

            private static string SearchPath()
            {
                string path = Environment.GetEnvironmentVariable(PathVariable) ?? string.Empty;
                // Adds the usual macOS tool folders to the search path.
                // An Editor started from the Hub does not inherit the shell's PATH.
                return IsWindows ? path : string.Join(Path.PathSeparator.ToString(), new[] { path }.Concat(s_macToolFolders));
            }

            private static string FindOnPath(string command)
            {
                string[] names = IsWindows ? new[] { command + ".exe", command + ".cmd", command + ".bat" } : new[] { command };
                foreach (string folder in SearchPath().Split(Path.PathSeparator))
                {
                    if (folder.Length == 0 || !Path.IsPathRooted(folder))
                        continue;
                    foreach (string name in names)
                    {
                        string candidate = Path.Combine(folder, name);
                        if (File.Exists(candidate))
                            return candidate;
                    }
                }
                return null;
            }

            private static void DeleteFolder(string folder)
            {
                try
                {
                    Directory.Delete(folder, true);
                }
                catch (IOException exception)
                {
                    Debug.LogWarning(LogPrefix + "could not delete " + folder + ": " + exception.Message);
                }
                catch (UnauthorizedAccessException exception)
                {
                    Debug.LogWarning(LogPrefix + "could not delete " + folder + ": " + exception.Message);
                }
            }
        }

        private sealed class UploadException : Exception
        {
            public UploadException(string message)
                : base(message)
            {
            }
        }

        // The subset of google-services.json that holds the app ids.
        // Fields keep the file's snake_case keys because JsonUtility matches names literally.
#pragma warning disable 0649
        [Serializable]
        private sealed class GoogleServices
        {
            public Client[] client;
        }

        [Serializable]
        private sealed class Client
        {
            public ClientInfo client_info;
        }

        [Serializable]
        private sealed class ClientInfo
        {
            public string mobilesdk_app_id;
            public AndroidClientInfo android_client_info;
        }

        [Serializable]
        private sealed class AndroidClientInfo
        {
            public string package_name;
        }
#pragma warning restore 0649
    }
}
#endif
