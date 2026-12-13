using AiIme.Core.Composition;
using AiIme.Core.Models;

namespace AiIme.Core.Dictionary;

/// <summary>
/// 基于前缀树（Trie）的拼音词典。
/// 同时建立全拼索引与首字母索引，支持：
/// - 全拼前缀：如 "nihao" 切分为 ni/hao -> "你好(ni hao)"；
/// - 首字母前缀：如 "nh" -> "你好"。
/// 数据来自 TSV：word\tpinyin(空格分隔)\tinitials\tbaseFreq。
/// </summary>
public sealed class TrieDictionary : IPinyinDictionary
{
    private sealed class Node
    {
        public Dictionary<char, Node> Children { get; } = new();
        public List<Candidate> Words { get; } = new();
    }

    /// <summary>TSV 的一行，去重在建树之前完成。</summary>
    private sealed class Row
    {
        public required string Word { get; init; }
        public required string Pinyin { get; init; }
        public required string Initials { get; init; }
        public double Base { get; set; }
        public int Index { get; set; }
    }

    private readonly string _dataPath;
    private readonly Node _fullRoot = new();
    private readonly Node _initialRoot = new();
    private readonly HashSet<string> _syllables = new(StringComparer.Ordinal);
    private bool _loaded;

    /// <summary>一次召回返回的基础候选上限，避免单字母前缀带出整棵子树撑爆候选窗。</summary>
    public int MaxRecall { get; init; } = 300;

    /// <summary>基础词频归一化上限，避免高频词在打分时压过个人权重。</summary>
    public double MaxBaseFrequency { get; init; } = 10000.0;

    /// <summary>
    /// 构造词典。<paramref name="dataPath"/> 可以是单个 TSV 文件，
    /// 也可以是包含多个 TSV 的目录（目录下按文件名排序合并加载）。
    /// </summary>
    public TrieDictionary(string dataPath)
    {
        _dataPath = dataPath ?? throw new ArgumentNullException(nameof(dataPath));
    }

    public void Load()
    {
        _fullRoot.Children.Clear();
        _fullRoot.Words.Clear();
        _initialRoot.Children.Clear();
        _initialRoot.Words.Clear();
        _syllables.Clear();

        var rows = new List<Row>();
        foreach (var file in ResolveFiles())
        {
            ParseFile(file, rows);
        }

        foreach (var row in Dedupe(rows))
        {
            foreach (var syllable in row.Pinyin.Split(' ', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
            {
                _syllables.Add(syllable);
            }

            var candidate = new Candidate
            {
                Text = row.Word,
                Pinyin = row.Pinyin,
                Initials = row.Initials,
                Source = CandidateSource.Dictionary,
                BaseFrequency = row.Base,
                EntryIndex = row.Index,
            };

            Insert(_fullRoot, row.Pinyin.Replace(' ', '\0'), candidate);
            if (row.Initials.Length > 0) Insert(_initialRoot, row.Initials, candidate);
        }

        _loaded = true;
    }

    private IEnumerable<string> ResolveFiles()
    {
        if (Directory.Exists(_dataPath))
        {
            return Directory.EnumerateFiles(_dataPath, "*.tsv")
                .OrderBy(Path.GetFileName, StringComparer.OrdinalIgnoreCase)
                .ToList();
        }

        return File.Exists(_dataPath) ? new[] { _dataPath } : Array.Empty<string>();
    }

    private void ParseFile(string file, List<Row> rows)
    {
        foreach (var raw in File.ReadLines(file))
        {
            if (string.IsNullOrWhiteSpace(raw)) continue;
            var parts = raw.Split('\t');
            if (parts.Length < 3) continue;

            var word = parts[0].Trim();
            var pinyin = parts[1].Trim();
            var initials = parts[2].Trim();
            var freq = parts.Length >= 4 && double.TryParse(parts[3], out var f) ? f : 1.0;
            if (string.IsNullOrEmpty(word) || string.IsNullOrEmpty(pinyin)) continue;

            rows.Add(new Row
            {
                Word = word,
                Pinyin = pinyin,
                Initials = initials,
                Base = Normalize(freq),
                Index = rows.Count,
            });
        }
    }

    /// <summary>
    /// 同一 (词, 拼音) 在多个 TSV 里重复时只留一条：取词频最大的那条（同频取先出现的）。
    /// 两个词库（MIT 通用 + HSK 基础）有约一万条重叠，且词频口径不同——
    /// 例如「世界杯」在 MIT 里是 1650、在 HSK 里是 8383。保留"先读到的那条"会让
    /// 结果依赖文件顺序，也和 Zig 侧不一致（那边按 key + base 降序取第一条）。
    /// </summary>
    private static List<Row> Dedupe(List<Row> rows)
    {
        var keep = new Dictionary<(string, string), Row>(rows.Count);
        var order = new List<Row>(rows.Count);

        foreach (var row in rows)
        {
            var key = (row.Pinyin.Replace(' ', '\0'), row.Word);
            if (keep.TryGetValue(key, out var existing))
            {
                if (row.Base > existing.Base)
                {
                    existing.Base = row.Base;
                    existing.Index = row.Index;
                }
                continue;
            }

            keep[key] = row;
            order.Add(row);
        }

        return order;
    }

    private double Normalize(double freq) =>
        freq <= 0 ? 0 : Math.Min(1.0, freq / MaxBaseFrequency);

    private static void Insert(Node root, string key, Candidate candidate)
    {
        var node = root;
        foreach (var ch in key)
        {
            if (!node.Children.TryGetValue(ch, out var child))
            {
                child = new Node();
                node.Children[ch] = child;
            }
            node = child;
        }
        // 同一词条可能有多读音，去重保留首条。
        if (!node.Words.Any(w => w.Text == candidate.Text))
        {
            node.Words.Add(candidate);
        }
    }

    public IReadOnlyList<Candidate> Recall(string pinyinPrefix)
    {
        if (!_loaded) Load();
        if (string.IsNullOrWhiteSpace(pinyinPrefix)) return Array.Empty<Candidate>();

        var key = pinyinPrefix.Trim().ToLowerInvariant();
        var results = new List<Candidate>();

        // 1. 全拼：先切分为音节序列，按音节前缀在全拼索引上召回。
        var tokens = PinyinSegmenter.Segment(key, _syllables);
        CollectFull(_fullRoot, tokens, results);

        if (results.Count > 0)
        {
            // 精确匹配 = 词条音节数与查询音节数一致（等价于 Zig 侧的 key 长度相等）。
            int fullKeyLen = tokens.Sum(t => t.Length) + Math.Max(0, tokens.Count - 1);
            foreach (var c in results) c.Exact = c.Pinyin.Length == fullKeyLen;
        }
        else
        {
            // 2. 首字母兜底：全拼无命中时，再按首字母索引补充（如 "sj" -> 世界/时间）。
            Collect(_initialRoot, key, results);
            foreach (var c in results) c.Exact = c.Initials.Length == key.Length;
        }

        // 去重后按四级全序排一遍再截断：这样"截断前的 300 条"与 Zig 侧 collectTopK
        // 取到的集合一致，跨引擎对拍才有意义（见 Candidate.CompareKey）。
        var ordered = results
            .GroupBy(c => c.Text)
            .Select(g => g.First())
            .ToList();
        ordered.Sort(Candidate.CompareKey);

        if (ordered.Count > MaxRecall) ordered.RemoveRange(MaxRecall, ordered.Count - MaxRecall);
        return ordered;
    }

    /// <summary>
    /// 按音节序列在全拼索引上导航：除最后一个音节外，每个音节后必须跟音节分隔符 \0；
    /// 最后一个音节允许是未拼完的前缀，收集其整棵子树。
    /// </summary>
    private static void CollectFull(Node root, IReadOnlyList<string> tokens, List<Candidate> results)
    {
        if (tokens.Count == 0) return;

        var node = root;
        for (int t = 0; t < tokens.Count; t++)
        {
            var token = tokens[t];
            bool last = t == tokens.Count - 1;

            foreach (var ch in token)
            {
                if (!node.Children.TryGetValue(ch, out var child)) return;
                node = child;
            }

            if (!last)
            {
                if (!node.Children.TryGetValue('\0', out var separator)) return;
                node = separator;
            }
        }

        CollectSubtree(node, results);
    }

    private static void Collect(Node root, string key, List<Candidate> results)
    {
        var node = root;
        foreach (var ch in key)
        {
            if (!node.Children.TryGetValue(ch, out var child)) return;
            node = child;
        }

        CollectSubtree(node, results);
    }

    private static void CollectSubtree(Node node, List<Candidate> results)
    {
        var stack = new Stack<Node>();
        stack.Push(node);
        while (stack.Count > 0)
        {
            var current = stack.Pop();
            results.AddRange(current.Words);
            foreach (var child in current.Children.Values)
            {
                stack.Push(child);
            }
        }
    }
}
