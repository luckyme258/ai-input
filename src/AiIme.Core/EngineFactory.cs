using AiIme.Core.Dictionary;
using AiIme.Core.Learning;
using AiIme.Core.Ranking;
using AiIme.Core.Store;
using AiIme.Core.Zig;

namespace AiIme.Core;

/// <summary>
/// Core 引擎组装结果：词典、学习器、排序器与记忆存储。
/// 外壳（WPF 辅助工具 / TSF 文本服务）统一从 <see cref="Create"/> 取得依赖，
/// 避免在两处重复装配。
/// </summary>
public sealed record EngineBundle(
    IPinyinDictionary Dictionary,
    HabitLearner Learner,
    CandidateRanker Ranker,
    IUserProfileStore Store)
{
    /// <summary>当前跑的是不是 Zig 引擎（灰度时用来显示状态）。</summary>
    public bool IsZig => Dictionary is ZigDictionary;
}

/// <summary>
/// 引擎组装工厂：加载本地词典、打开本机记忆库，创建学习与排序组件。
///
/// 两套引擎共存，用环境变量 <c>AIIME_ENGINE=zig</c> 切换，默认仍是 C#。
/// 这样灰度/回滚只需要改一个配置项，不用重编译——见路线文档 M3。
/// </summary>
public static class EngineFactory
{
    /// <summary>设为 <c>zig</c> 时改用 aiime.dll；其他任何值（含未设置）走 C# Trie。</summary>
    public const string EngineModeVariable = "AIIME_ENGINE";

    /// <summary>
    /// 配置文件方式的引擎开关：<c>%LOCALAPPDATA%\AiIme\engine.txt</c>，内容 <c>zig</c> 或 <c>cs</c>。
    ///
    /// 为什么还要这个：TSF 是**被宿主进程加载**的（explorer/chrome/Word），
    /// 环境变量得改到每个宿主身上去，不现实；而试打页是独立进程，环境变量最方便。
    /// 所以优先级是「环境变量 &gt; 配置文件 &gt; 默认 C#」——试打页用环境变量，
    /// 装进系统后用配置文件。
    /// </summary>
    public static string EngineModeFile => Path.Combine(AppDataDirectory, "engine.txt");

    /// <summary>个人数据目录：便携优先，见 <see cref="ResolveDataDirectory"/>。</summary>
    public static string AppDataDirectory { get; } = ResolveDataDirectory();

    /// <summary>
    /// 数据目录三档，按优先级：
    /// <list type="number">
    /// <item><c>AIIME_HOME</c> 环境变量（测试、多实例、把数据放到别处）</item>
    /// <item>程序目录下存在 <c>portable.txt</c> → 就用程序目录（便携版：拷走目录＝带走全部记忆）</item>
    /// <item>默认 <c>%LOCALAPPDATA%\AiIme</c></item>
    /// </list>
    ///
    /// 为什么第 2 档要一个显式标记文件、而不是"有 profile.db 就算便携"：
    /// 用户把安装版目录误拷到别处不会突然换数据家；反过来便携包首发时也还没有 profile.db。
    /// </summary>
    private static string ResolveDataDirectory()
    {
        var env = Environment.GetEnvironmentVariable("AIIME_HOME");
        if (!string.IsNullOrWhiteSpace(env)) return env;

        try
        {
            if (File.Exists(Path.Combine(ModuleDirectory(), "portable.txt"))) return ModuleDirectory();
        }
        catch
        {
            // 目录不可读就落回默认，不能让输入法因为找目录失败起不来。
        }

        return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "AiIme");
    }

    /// <summary>
    /// 本程序集（AiIme.Core.dll）所在目录。
    ///
    /// 不能用 <see cref="Environment.ProcessPath"/>：TSF 是被宿主加载的，
    /// 那个进程是 notepad.exe，拿到的会是宿主的目录。
    /// </summary>
    private static string ModuleDirectory()
    {
        var location = typeof(EngineFactory).Assembly.Location;
        if (!string.IsNullOrEmpty(location)) return Path.GetDirectoryName(location)!;
        return AppContext.BaseDirectory;
    }

    /// <summary>
    /// 按默认路径组装引擎。词典目录由 <see cref="DictPaths.ResolveDefaultDirectory(string?)"/> 定位；
    /// <paramref name="anchorDirectory"/> 为外壳提供的程序集目录锚点（comhost 下 BaseDirectory 可能为空）。
    /// </summary>
    public static EngineBundle Create(string? anchorDirectory = null)
    {
        return IsZigMode(ResolveMode()) ? CreateZig(anchorDirectory) : CreateManaged(anchorDirectory);
    }

    /// <summary>当前生效的引擎模式原值（用于日志：要能一眼看出"到底谁让它走了 Zig"）。</summary>
    public static string ResolveMode()
    {
        var env = Environment.GetEnvironmentVariable(EngineModeVariable);
        if (!string.IsNullOrWhiteSpace(env)) return env;

        try
        {
            if (File.Exists(EngineModeFile))
            {
                var text = File.ReadAllText(EngineModeFile).Trim();
                if (text.Length > 0) return text;
            }
        }
        catch
        {
            // 配置文件读不了就当没配，不阻断输入法启动。
        }

        return "cs";
    }

    private static bool IsZigMode(string? mode)
        => string.Equals(mode?.Trim(), "zig", StringComparison.OrdinalIgnoreCase);

    private static EngineBundle CreateManaged(string? anchorDirectory)
    {
        var store = new SqliteProfileStore();

        var dictionary = new TrieDictionary(DictPaths.ResolveDefaultDirectory(anchorDirectory));
        dictionary.Load();

        var learner = new HabitLearner(store);
        var ranker = new CandidateRanker(store);

        return new EngineBundle(dictionary, learner, ranker, store);
    }

    /// <summary>
    /// Zig 引擎：词典与排序都在 DLL 里，C# 只保留"学习写入"这一侧。
    ///
    /// 学习仍然写 profile.db（SqliteProfileStore 不变，磁盘唯一写者），
    /// 写成功后通过 <see cref="ILearnSink"/> 把同一份增量同步给 C 侧内存快照
    /// （<c>ai_ime_learn*</c>），所以本次会话新学的词**立刻生效**，不必重启。
    /// </summary>
    private static EngineBundle CreateZig(string? anchorDirectory)
    {
        var store = new SqliteProfileStore();

        var dictPath = ResolveZigDictionaryPath(anchorDirectory);
        var profilePath = ResolveProfilePath();

        var engine = ZigEngine.Open(dictPath, profilePath);
        var dictionary = new ZigDictionary(engine);

        var learner = new HabitLearner(store, dictionary);
        var ranker = new PassThroughRanker();

        return new EngineBundle(dictionary, learner, ranker, store);
    }

    /// <summary>
    /// 找 Zig 能吃的词典：优先 <c>dict.bin</c>（预编译，21 ms），退而求其次用 TSV 目录
    /// （216 ms）。Zig 侧 Dict.open 靠文件头 magic 自己识别，所以两种都能直接传。
    /// </summary>
    private static string ResolveZigDictionaryPath(string? anchorDirectory)
    {
        var env = Environment.GetEnvironmentVariable("AIIME_ZIG_DICT");
        if (!string.IsNullOrWhiteSpace(env) && (File.Exists(env) || Directory.Exists(env))) return env;

        var baseDir = ResolveBaseDirectory(anchorDirectory);

        foreach (var candidate in new[]
                 {
                     Path.Combine(baseDir, "dict.bin"),
                     Path.Combine(baseDir, "data", "dict.bin"),
                 })
        {
            if (File.Exists(candidate)) return candidate;
        }

        // 没有 dict.bin 就用原始 TSV 目录；Zig 侧读 TSV 慢 10 倍但结果一致。
        return DictPaths.ResolveDefaultDirectory(anchorDirectory);
    }

    private static string? ResolveProfilePath()
    {
        try
        {
            var path = Path.Combine(AppDataDirectory, "profile.db");
            return File.Exists(path) ? path : null;
        }
        catch
        {
            return null;
        }
    }

    private static string ResolveBaseDirectory(string? anchorDirectory)
    {
        if (!string.IsNullOrWhiteSpace(anchorDirectory)) return anchorDirectory;
        var module = Environment.ProcessPath;
        return string.IsNullOrWhiteSpace(module)
            ? AppContext.BaseDirectory
            : Path.GetDirectoryName(module)!;
    }
}
