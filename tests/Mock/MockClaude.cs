// Mock Claude Code executable for DeviceGuider tests (C# 5 / .NET Framework, compiled on demand).
//  * 'auth status ...'  prints %CLAUDE_CONFIG_DIR%\mock-auth.json (exit 0) or {"loggedIn":false} (exit 1).
//  * '--version'        prints a version line.
//  * anything else      prints MOCK-OUTPUT and exits with %MOCK_CLAUDE_EXIT% (default 0).
// Every invocation is appended as one JSON line to %MOCK_CLAUDE_LOG% when set.
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

public static class MockClaude
{
    [DllImport("kernel32.dll")] static extern IntPtr GetStdHandle(int nStdHandle);
    [DllImport("kernel32.dll")] static extern int GetFileType(IntPtr hFile);

    static string J(string s)
    {
        if (s == null) return "null";
        var b = new StringBuilder("\"");
        foreach (char c in s)
        {
            if (c == '"') b.Append("\\\"");
            else if (c == '\\') b.Append("\\\\");
            else if (c < 0x20) b.AppendFormat("\\u{0:x4}", (int)c);
            else b.Append(c);
        }
        return b.Append('"').ToString();
    }

    public static int Main(string[] args)
    {
        Console.OutputEncoding = new UTF8Encoding(false);
        string configDir = Environment.GetEnvironmentVariable("CLAUDE_CONFIG_DIR");
        string stdin = null;
        if (Console.IsInputRedirected) { Console.InputEncoding = new UTF8Encoding(false); stdin = Console.In.ReadToEnd(); }
        int stdoutType = GetFileType(GetStdHandle(-11));

        string log = Environment.GetEnvironmentVariable("MOCK_CLAUDE_LOG");
        if (!string.IsNullOrEmpty(log))
        {
            var sb = new StringBuilder("{\"args\":[");
            for (int i = 0; i < args.Length; i++) { if (i > 0) sb.Append(','); sb.Append(J(args[i])); }
            sb.Append("],\"cwd\":").Append(J(Environment.CurrentDirectory));
            sb.Append(",\"configDir\":").Append(J(configDir));
            sb.Append(",\"workspace\":").Append(J(Environment.GetEnvironmentVariable("DG_WORKSPACE")));
            sb.Append(",\"azureConfigDir\":").Append(J(Environment.GetEnvironmentVariable("AZURE_CONFIG_DIR")));
            sb.Append(",\"basecampProfile\":").Append(J(Environment.GetEnvironmentVariable("BASECAMP_PROFILE")));
            sb.Append(",\"browser\":").Append(J(Environment.GetEnvironmentVariable("BROWSER")));
            sb.Append(",\"stdin\":").Append(J(stdin));
            sb.Append(",\"stdoutType\":").Append(stdoutType);
            sb.Append("}\n");
            File.AppendAllText(log, sb.ToString(), new UTF8Encoding(false));
        }

        if (args.Length >= 2 && args[0] == "auth" && args[1] == "status")
        {
            string f = configDir == null ? null : Path.Combine(configDir, "mock-auth.json");
            if (f != null && File.Exists(f)) { Console.WriteLine(File.ReadAllText(f)); return 0; }
            Console.WriteLine("{\"loggedIn\": false, \"configDirectory\": " + J(configDir) + "}");
            return 1;
        }
        if (args.Length >= 1 && args[0] == "--version") { Console.WriteLine("9.9.9 (Mock Claude)"); return 0; }

        Console.WriteLine("MOCK-OUTPUT");
        int code;
        return int.TryParse(Environment.GetEnvironmentVariable("MOCK_CLAUDE_EXIT"), out code) ? code : 0;
    }
}
