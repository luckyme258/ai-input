using System.Windows;
using AiIme.Core;
using AiIme.Core.Dictionary;
using AiIme.Core.Store;
using AiIme.Core.Zig;
using AiIme.Shell.Clipboard;
using AiIme.Shell.Hotkey;

namespace AiIme.Shell;

/// <summary>
/// 应用启动入口：组装 Core 层依赖（存储 / 学习 / 排序 / 词典）并挂载主候选窗。
/// 辅助工具形态：自己窗口拼句 -> 选词上屏 -> 剪贴板自动粘贴；全局热键仅用于唤起本窗口，
/// 不拦截、不改写系统输入链路。
///
/// 引擎由 <see cref="EngineFactory"/> 决定：环境变量 <c>AIIME_ENGINE=zig</c> 时走 aiime.dll，
/// 否则走原来的 C# Trie。窗口标题会显示当前引擎，方便试打页对比。
/// </summary>
public partial class App : Application
{
    // 默认唤起热键：Ctrl + 空格（VK_SPACE = 0x20）。后续可挪到配置文件。
    private const HotkeyModifiers InvokeModifiers = HotkeyModifiers.Control;
    private const int InvokeVirtualKey = 0x20;

    private EngineBundle? _bundle;
    private SqliteProfileStore? _store;
    private IGlobalHotkey? _hotkey;

    private void OnStartup(object sender, StartupEventArgs e)
    {
        try
        {
            _bundle = EngineFactory.Create();
            _store = _bundle.Store as SqliteProfileStore;

            var mode = Environment.GetEnvironmentVariable(EngineFactory.EngineModeVariable) ?? "(未设置)";
            var abi = _bundle.IsZig ? ZigEngine.VersionText : "-";
            ShellLog.Write($"启动：模式={mode} 引擎={(_bundle.IsZig ? "Zig/aiime.dll" : "C#/Trie")} " +
                           $"abi={abi} 词典={DictionaryDesc(_bundle.Dictionary)}");
        }
        catch (Exception ex)
        {
            // WinExe 启动失败时用户只会看到"点了一下，什么都没发生"，所以这里必须落盘。
            ShellLog.Write($"启动失败：{ex}");
            MessageBox.Show($"引擎启动失败：{ex.Message}\n\n日志：{ShellLog.Path}", "ai-input",
                MessageBoxButton.OK, MessageBoxImage.Error);
            Shutdown(1);
            return;
        }

        var mainWindow = new MainWindow(_bundle.Dictionary, _bundle.Learner, _bundle.Ranker, new ClipboardPoster(), _bundle.Store)
        {
            WindowStartupLocation = WindowStartupLocation.CenterScreen,
            Title = _bundle.IsZig ? "ai-input · Zig 引擎" : "ai-input",
        };

        _hotkey = new Win32GlobalHotkey();
        _hotkey.Pressed += (_, _) => mainWindow.ActivateForInput();
        if (!_hotkey.Register(InvokeModifiers, InvokeVirtualKey))
        {
            // 热键被占用时不阻断启动，仅记录；窗口仍可手动打开。
            Console.WriteLine("全局热键注册失败（可能被其他程序占用），已跳过热键唤起。");
        }

        mainWindow.Show();
    }

    private static string DictionaryDesc(IPinyinDictionary dictionary)
        => dictionary switch
        {
            ZigDictionary => "Zig（dict.bin / TSV 由 C 侧识别）",
            TrieDictionary => "C#（TSV 目录）",
            _ => dictionary.GetType().Name,
        };

    protected override void OnExit(ExitEventArgs e)
    {
        _hotkey?.Dispose();

        // Zig 引擎的句柄要显式关：DLL 里的 Threaded io 和词典缓冲都在它手上。
        if (_bundle?.Dictionary is IDisposable disposableDictionary) disposableDictionary.Dispose();

        _store?.Dispose();
        base.OnExit(e);
    }
}
