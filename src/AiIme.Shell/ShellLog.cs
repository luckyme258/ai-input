using System.IO;
using System.Text;

namespace AiIme.Shell;

/// <summary>
/// 极简启动日志：%LOCALAPPDATA%\AiIme\shell.log，每次启动追加一次。
///
/// 为什么需要它：这是个 WinExe，启动失败时没有任何窗口能显示原因，
/// 用户只会看到"点了一下，什么都没发生"。试打页阶段尤其需要能回答
/// 「刚才那次到底加载的是 C# 引擎还是 Zig 引擎」。
///
/// 只写启动与异常，不写按键内容——输入法不能把用户打了什么记到磁盘上。
/// </summary>
internal static class ShellLog
{
    private static readonly object Gate = new();

    public static string Path { get; } = BuildPath();

    private static string BuildPath()
    {
        var dir = System.IO.Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "AiIme");
        Directory.CreateDirectory(dir);
        return System.IO.Path.Combine(dir, "shell.log");
    }

    public static void Write(string message)
    {
        try
        {
            lock (Gate)
            {
                File.AppendAllText(
                    Path,
                    $"{DateTimeOffset.Now:yyyy-MM-dd HH:mm:ss.fff} {message}{Environment.NewLine}",
                    Encoding.UTF8);
            }
        }
        catch
        {
            // 日志失败绝不能影响启动。
        }
    }
}
