// Test shim for the VS suite: compiled at test time (Windows PowerShell Add-Type, C# 5) into a console exe that
// dispatch-external.ps1 starts as the codex exe from a temp vendors.json. It runs
//   <pwsh> -NoProfile -NonInteractive -File <fake-codex.ps1>
// with its own argv passed base64-encoded (UTF-8, NUL-joined) in FAKE_CODEX_ARGV, because pwsh -File would read
// "--", "-" and "-x" tokens as its own. The two paths come from <this exe>.target (line 1 pwsh, line 2 script).
// stdin, stdout and stderr are inherited; the exit code is passed back. No model, no network.
using System;
using System.Diagnostics;
using System.IO;
using System.Text;

internal static class FakeCodexShim
{
    private static int Main(string[] args)
    {
        string self = System.Reflection.Assembly.GetEntryAssembly().Location;
        string[] target = File.ReadAllLines(self + ".target");
        ProcessStartInfo psi = new ProcessStartInfo(target[0], "-NoProfile -NonInteractive -File \"" + target[1] + "\"");
        psi.UseShellExecute = false;
        psi.EnvironmentVariables["FAKE_CODEX_ARGV"] = Convert.ToBase64String(Encoding.UTF8.GetBytes(string.Join("\0", args)));
        using (Process p = Process.Start(psi))
        {
            p.WaitForExit();
            return p.ExitCode;
        }
    }
}
