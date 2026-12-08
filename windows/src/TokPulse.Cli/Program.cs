// tokpulse-cli (Windows/any OS): prints the same MonitorSnapshot the panel renders.
//   tokpulse-cli snapshot [--db PATH] [--app-data DIR]
//   tokpulse-cli statusline status|install|uninstall --config-dir DIR --helper PATH
using TokPulse.Core;

string? Arg(string n) { var i = Array.IndexOf(args, n); return i >= 0 && i + 1 < args.Length ? args[i + 1] : null; }
var paths = TokPulsePaths.ForCurrentOS(Arg("--app-data"));
switch (args.FirstOrDefault() ?? "snapshot")
{
    case "apply-update":
        return await WindowsUpdateInstaller.ApplyAsync(Arg("--plan") ?? throw new ArgumentException("Missing update plan"));
    case "snapshot":
        var w = new EngineWorker(paths, Arg("--helper"), AppSettings.Load(paths.SettingsFile));
        var sw = System.Diagnostics.Stopwatch.StartNew();
        var snap = w.Bootstrap(Arg("--db"));
        Console.Error.WriteLine($"snapshot in {sw.Elapsed.TotalSeconds:F2}s");
        Console.WriteLine(SnapshotJson.Serialize(snap));
        break;
    case "statusline":
        var inst = new StatusLineInstaller(paths, Arg("--helper") ?? Path.Combine(AppContext.BaseDirectory, "tokpulse-statusline.exe"));
        var dir = Arg("--config-dir") ?? paths.DefaultClaudeConfigDir;
        var sub = args.Skip(1).FirstOrDefault() ?? "status";
        if (sub == "install") inst.Install(dir); else if (sub == "uninstall") inst.Uninstall(dir);
        Console.WriteLine(inst.GetState(dir));
        break;
    default: Console.Error.WriteLine("unknown command"); return 2;
}
return 0;
