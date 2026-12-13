using AiIme.Core;
using AiIme.Core.Composition;
using AiIme.Core.Models;

namespace AiIme.Smoke;

/// <summary>
/// 引擎装配冒烟：在**指定目录**里按 <see cref="EngineFactory"/> 的真实逻辑拉起引擎，
/// 跑一次召回 + 一次学习，把结果打出来。
///
/// 为什么要它：TSF 是被宿主进程加载的，装进系统才能真验；但"能不能在这个目录下
/// 找到 aiime.dll / dict.bin 并按配置切到 Zig"这件事**不需要注册表就能验**。
/// 用法（把本程序输出拷进目标目录再跑，这样 AppContext.BaseDirectory 就是被测目录）：
///
///   dotnet AiIme.Smoke.dll [目录]     # 省略则用程序所在目录
///
/// 退出码：0 正常；1 引擎起不来；2 召回为空（多半是词典没找到）。
/// </summary>
internal static class Program
{
    private static int Main(string[] args)
    {
        var dir = args.Length > 0 && !string.IsNullOrWhiteSpace(args[0])
            ? Path.GetFullPath(args[0])
            : AppContext.BaseDirectory;

        Console.WriteLine($"探测目录 : {dir}");
        Console.WriteLine($"进程目录 : {AppContext.BaseDirectory}");
        Console.WriteLine($"模式原值 : {EngineFactory.ResolveMode()}（配置文件 {EngineFactory.EngineModeFile}）");
        Console.WriteLine($"aiime.dll: {(File.Exists(Path.Combine(dir, "aiime.dll")) ? "有" : "无")}");
        Console.WriteLine($"dict.bin : {(File.Exists(Path.Combine(dir, "dict.bin")) ? "有" : "无")}");

        EngineBundle bundle;
        try
        {
            bundle = EngineFactory.Create(dir);
        }
        catch (Exception ex)
        {
            Console.WriteLine($"✗ 引擎装配失败：{ex.GetType().Name}: {ex.Message}");
            return 1;
        }

        Console.WriteLine($"引擎     : {(bundle.IsZig ? "Zig（aiime.dll）" : "C#（Trie）")}");

        var pipeline = new CandidatePipeline(bundle.Dictionary, bundle.Ranker);
        var ctx = new InputContext { PreviousWords = new[] { "你好" } };
        var top = pipeline.Query("shijie", ctx, 5);

        Console.WriteLine($"召回 shijie: {string.Join(" ", top.Select(c => c.Text))}");
        if (top.Count == 0)
        {
            Console.WriteLine("✗ 召回为空，词典大概没加载上");
            return 2;
        }

        // 学习闭环：写盘（这里用真实 store）+ 通知内存快照，然后立刻再查一次。
        var before = top.FirstOrDefault(c => c.Text == "世界杯")?.Score;
        bundle.Learner.RecordCommit("世界杯", new InputContext(), wasCorrection: true);
        var after = pipeline.Query("shijie", new InputContext(), 5);

        var hit = after.FirstOrDefault(c => c.Text == "世界杯");
        Console.WriteLine($"学习后世界杯: {(hit == null ? "未召回" : $"score={hit.Score:F4} rank={after.ToList().IndexOf(hit) + 1}")}" +
                          (before.HasValue ? $"（学之前 {before.Value:F4}）" : "（学之前未在前 5）"));

        if (bundle.Dictionary is IDisposable d) d.Dispose();
        if (bundle.Store is IDisposable s) s.Dispose();

        Console.WriteLine("冒烟完成 ✅");
        return 0;
    }
}
