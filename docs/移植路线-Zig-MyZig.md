# 移植路线：ai-input → Zig + MyZig

> 基线：`main` @ `6c73538`（2026-11-19）
> 撰写：2026-12-13
> 结论口径：**分层决策，不整体重写**。引擎换 Zig，TSF 外壳与候选窗保持现状，MyZig 只接管配套面板。

---

## 0. 一页结论

| 层 | 现状 | 处置 | 一句话理由 |
|---|---|---|---|
| `AiIme.Core`（892 行） | C# 纯托管 | **换成 Zig**，先做可单测库，再考虑接入 | 全是字符与数字，零 Win32 依赖，可用现有测试对拍；顺带把词典从对象树换成扁平索引，首键延迟和内存都能降一个量级 |
| `AiIme.Tsf`（2258 行） | C# comhost + COM | **不动**（短期）；长期若要去 .NET，用 **C++ + MIDL** 重写，不用 Zig 手写 Com | comhost 白送了 `DllGetClassObject`、编组、托管托管；手写 14 个 TSF vtable 的收益是“框架自证”，代价是宿主进程崩溃域 |
| 候选窗（431 行） | 裸 Win32 + GDI | **不动**，最多改配色/圆角 | 它要活在别人的进程里、安全桌面上、没有消息循环；D3D/自绘框架在这里是负资产 |
| `AiIme.Shell`（490 行 WPF） | 自包含单文件 156 MB | **换成 MyZig 面板** | 这是 MyZig 的正确定位：独立应用、读本地库、做可视化；顺带砍掉 155 MB |
| 测试（629 行 xUnit） | 8 个测试文件 | **保留并加一层对拍脚本** | 移植期间它是唯一客观的等价性标准 |

**净效果（按推荐路线走完 M4）**：输入法主体不再多一份 C# 引擎实现，学习数据格式不变，安装包少 155 MB，多一个原生面板；TSF 行为的回归风险接近零，因为它一行没动。

---

## 1. 现状基线（实测，非估计）

### 1.1 代码构成

| 项目 | 文件/行 | 关键内容 |
|---|---|---|
| `AiIme.Core` | 15 / 892 | TrieDictionary 176、SqliteProfileStore 230、CandidateRanker 71、CompositionState 61、PinyinSegmenter 61、其余为模型与接口 |
| `AiIme.Tsf` | 27 / 2258 | CandidateWindow 431、KeyEventSink 422、EditSession 247、TsfRegistrar 248、AiImeTextService 149、CompositionComposer 146、`Com/*` 互操作声明约 470 |
| `AiIme.Shell` | 10 / 490 | MainWindow 177 + 49 XAML、Win32GlobalHotkey 74、ClipboardPoster 68 |
| `tests` | 8 / 629 | 切分、TriE、排序、学习、SQLite、状态机 |

### 1.2 运行时形态

- **TSF 外壳**：`EnableComHosting` 的框架依赖 COM 组件，目标机必须有 .NET 8 运行时；注册做两件事——写 `HKLM\SOFTWARE\Classes\CLSID\{…}\InprocServer32` 指向 `AiIme.Tsf.comhost.dll`（`ThreadingModel=Both`），再 `CoCreateInstance(CLSID_TF_InputProcessorProfiles)` 调 `Register` + `AddLanguageProfile`。
- **WPF 外壳**：自包含单文件约 156 MB，只承担“候选列表 + 剪贴板粘贴 + 全局热键唤起”的原型职责。
- **候选窗**：`WS_POPUP | WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE`，GDI 绘制，**不另起消息循环**，选词完全靠 `ITfKeyEventSink` 的按键，窗口只做静态展示。

### 1.3 引擎的关键事实（决定移植难度）

| 事实 | 数值/细节 | 对移植的意义 |
|---|---|---|
| 词典规模 | 89,582 条（`common-mit.tsv` 78,204 + `hsk-basic.tsv` 11,378），2.2 MB TSV | 全量加载可行，但必须换数据结构 |
| 索引 | 两棵字符 Trie：全拼（音节用 `\0` 分隔）+ 首字母 | 分隔符让“整词前缀”在字节序上也连续 → 可换成排序数组 |
| 切分 | 最长匹配，音节上限 6，`a/o/e` 可单字成节；输入含空格直接按空格切 | 纯 ASCII 逻辑，字节级可 1:1 移植 |
| 召回 | 全拼优先；**仅当全拼 0 命中**才走首字母兜底；按词去重、按基础词频降序、上限 300 | 兜底顺序和 300 上限是行为的一部分，必须保真 |
| 排序 | `1.0·基础频 + 2.0·个人频 + 1.5·(log10(1+bigram)+log10(1+trigram)) + 0.8·会话近期 + 1.0·模型分` | 权重是 `init` 属性，等于配置项；`.NET OrderByDescending` 是**稳定排序** |
| 存储 | SQLite 三张表：`word_freq(word,freq,updated_at)`、`bigram(prev,next,count)`、`trigram(w1,w2,next,count)` | 表结构必须原样保留 = 用户升级不丢学习数据 |
| 并发 | 我 grep 过整个 Store：**没有 `PRAGMA`，没有 busy_timeout** | 每个宿主进程各载一份 DLL、各开一个连接写同一文件 → 潜在 `SQLITE_BUSY`，这是现存隐患 |

---

## 2. 判定标尺

先立三条尺子，后面的每个结论都能回到这里：

1. **跑在谁的进程里？** 进程内（宿主应用）→ 崩溃域是别人，任何“框架级”能力都要重新评估；独立进程 → 随便用。
2. **每键预算多少？** 按键回调的体感阈值约 10 ms。这条线以内只允许纯计算和一次批量查询，不允许创建设备、解析文件、逐条 SQL。
3. **能不能单测？** 能 → 换语言成本只是重写；不能（依赖 COM/Win32 时序）→ 换语言等于重新踩坑。

按这三条尺子，四层的结论已经注定：Core 三条全过，候选窗三条全不过，TSF 卡在第 1 和第 3 条。

### 2.1 MyZig 的边界（重要）

MyZig（zcat 0.17.1）是**应用框架**，不是进程内控件库。它的形态是：自建 `WS_OVERLAPPEDWINDOW`（含自绘标题栏 `WM_NCCALCSIZE`）、自带 `App.run()` 消息循环与 `SetTimer`、D3D11 交换链 + 场景树 + 脏区 diff、`theme.zig` 里明确写着“透出桌面要换呈现架构（DComp）”。

这套东西放在**独立 exe** 里是优势（0.66 MB、PerMonitorV2、暗色主题、虚拟列表、IME 输入框都验过）；放进**in-proc COM 组件**里就全是错配。这条边界决定了第 3.2/3.3/3.4 节的分工。

---

## 3. 分层迁移矩阵

### 3.1 Core：换，且顺手改数据结构

#### 3.1.1 文件级映射

| 现有（C#） | 目标（Zig） | 变化 | 理由 |
|---|---|---|---|
| `Models/Candidate.cs` `InputContext.cs` | `engine/model.zig` | class → struct，字符串改 `[]const u8`（UTF-8）+ arena 持有 | 消除 GC 与逐条分配；候选列表每键重建，必须零堆分配 |
| `Dictionary/TrieDictionary.cs` | `engine/dict.zig` | **Trie → 排序键数组 + 前缀区间二分** | 见 3.1.2 |
| `Composition/PinyinSegmenter.cs` | `engine/segment.zig` | 逐行等价移植（最长匹配 6、`a/o/e` 单节、空格分段） | 纯 ASCII，字节级 1:1；无收益的改动只会引入偏差 |
| `Composition/CompositionState.cs` | `engine/composition.zig` | 等价移植；候选数组改为调用方提供的缓冲 | 这是最热的一条路径，避免每键 malloc |
| `Ranking/CandidateRanker.cs` | `engine/rank.zig` | 权重与公式原样；**排序改稳定排序或加序号 tie-break** | .NET 的 `OrderByDescending` 稳定，`std.sort` 不稳定，不处理会出现“同分候选顺序漂移” |
| `Learning/HabitLearner.cs` `UserProfileStore.cs` | `engine/learn.zig` | 接口保留，实现换 | 学习语义（纠正加权、衰减）是产品资产 |
| `Store/SqliteProfileStore.cs` | `engine/store.zig` | **SQLite 保留**（amalgamation 由 `zig cc` 编入） | 数据兼容优先于自研存储；另补 `WAL + busy_timeout` |
| `Prediction/*` | `engine/predict.zig` | 只保留 vtable 形状与 `Null` 实现 | 接口是给 V3 小模型预留的，不能在这一轮丢掉 |
| `EngineFactory.cs` `DictPaths.cs` | `engine/root.zig` | 组装点 + 词典路径解析（`anchorDirectory` 在 comhost 下可能为空，这个坑要照抄） | 外壳传锚点目录的行为必须一致 |

#### 3.1.2 为什么 Trie 要换成“排序数组 + 前缀区间”

现在的索引是“每个字符一个 `Dictionary<char, Node>`”的对象树。89,582 条词、音节串平均 8~10 字符，节点数是百万级，每个节点一个对象头 + 一个字典 + 一个 `List<Candidate>`。C# 里这叫能用，Zig 里照抄就是自找麻烦：指针追逐对缓存极不友好、每个节点都要单独分配、首键要现场解析 2.2 MB TSV 建树。

关键观察：**原设计已经用了 `\0` 作音节分隔符**（`pinyin.Replace(' ', '\0')`）。这意味着

- 全拼键 `"ni\0hao"` 的所有扩展（`"ni\0hao\0ma"`、`"ni\0hao\0ma\0…"`）在字节序上是**连续区间**；
- 末音节未拼完时的“整棵子树”也正是同一前缀的连续区间。

所以一棵 Trie 能做的事，一个按字节序排好的 `(key, word, freq)` 数组加两次二分全都能做：定位下界、线性扫描区间、末音节用前缀区间、首字母索引单独一个数组。收益是三重：内存从“百万节点对象”降到“每词 12~16 字节索引 + 键区”，首键从“解析 + 建树”降到“mmap 一个预编译文件”，并且天然可做 `dict.bin` 预热缓存。

保真要照抄的两点：同词多读音**只保留第一条**（`Insert` 里的去重），区间内**按基础词频降序**取前 300（现在的实现是先排序再 `Take(MaxRecall)`，顺序影响结果）。

#### 3.1.3 存储层：保留 SQLite，但补三个 PRAGMA

表结构一行不改（`word_freq` / `bigram` / `trigram`），这样现有用户的学习记录直接可用。要补的是并发正确性：

| 项 | 现状 | 目标 | 理由 |
|---|---|---|---|
| `journal_mode` | 默认 rollback | `WAL` | 多进程（Chrome/Word/explorer 各一份 DLL）读写同一文件，WAL 下读不阻塞写 |
| `busy_timeout` | 未设（默认 0） | 2000 ms | 上屏写词频是后台动作，宁可等也不要失败丢学习 |
| `synchronous` | 默认 FULL | `NORMAL`（WAL 下安全） | 按键路径上的写不应拖到磁盘同步 |

另外 `Rank` 里“每键三次批量查询”的设计（词频 IN、bigram、trigram）必须保留——`docs/TSF联调手册.md` 9.10 记过“逐条读库导致按键卡顿”，这是踩过的坑，不是优化建议。

#### 3.1.4 Zig 化的三个真实差异（不是风格问题）

| 差异 | 具体表现 | 处理 |
|---|---|---|
| **UTF-16 ↔ UTF-8** | 词典是 UTF-8；TSF 的 `ITfRange::SetText` 要 UTF-16；候选词里可能出现 emoji（代理对） | 引擎内部一律 UTF-8，边界处 `std.unicode` 转换；禁止按 `u16` 下标切中文 |
| **panic = 崩宿主** | ReleaseFast 关掉安全检查后，越界是 UB；保留 ReleaseSafe 则 panic 直接冒泡进 Chrome | 热路径全量手写边界检查 + fuzz 词典解析 + 候选窗/按键路径 `catch` 到底；把“不 panic”当硬指标写进验收 |
| **无 GC** | 每键一条候选列表，C# 靠 GC 兜底，Zig 不能 | 引擎实例持有一块固定 arena，每键 `reset` 后重建；候选数组容量按 MaxRecall=300 预留 |

#### 3.1.5 对外接口：C ABI 先行

Core 的 C# 接口（`IPinyinDictionary` / `IUserProfileStore` / `ILanguagePredictor`）在 Zig 里用 vtable 结构体表达即可，但**对外的第一层应该是 C ABI**，理由是可灰度：

- `ai_ime_create(anchor_dir, opts) -> handle`
- `ai_ime_recall(handle, pinyin_utf8, ctx, out_candidates) -> count`
- `ai_ime_commit(handle, word_utf8)` / `ai_ime_clear(handle)` / `ai_ime_decay(handle, factor)`
- `ai_ime_destroy(handle)`

有了这层，M3 阶段可以做成“Zig 引擎 / 原 C# 引擎双跑对比”：同一串按键喂两边，比候选文本序列。跑够样本再切换，出问题一条开关回退。这比“一次换掉再联调”便宜一个数量级。

**估时**：892 行 → 约 1600 行 Zig（含 dict.bin 预编译与测试），业余 12~15 天。

---

### 3.2 TSF 外壳：不动；要去 .NET 就换 C++，不要用 Zig 手写 COM

#### 3.2.1 comhost 现在替你做的事

这三件在 C# 版本里是“免费”的，在 Zig 版本里全要自己实现：

1. `DllGetClassObject` + `IClassFactory` 导出（宿主只认这三个符号）；
2. 托管对象 ↔ COM 接口的编组与生命周期（含 `AddRef`/`Release`、跨公寓调用）；
3. 注册表 `InprocServer32` 的 HostingModel 约定，让 `regsvr32` 之外的注册路径也能工作。

#### 3.2.2 三个选项对比

| 选项 | 产物 | 目标机依赖 | 工作量 | 崩溃风险 | 适用前提 |
|---|---|---|---|---|---|
| **A. 保持 C#**（推荐短期） | comhost DLL | .NET 8 运行时 | 0 | 已稳定（v58） | 现在就想要面板与引擎收益 |
| **B. C++ 壳 + MIDL + Zig 引擎静态链接**（推荐长期） | 原生 DLL，1~3 MB | 无 | 15~20 人日 | 中（接口由 MIDL 生成，vtable 不会错） | 必须接受 CI 出包（需要 Windows SDK） |
| **C. Zig 手写 vtable** | 原生 DLL，<1 MB | 无 | 30~40 人日 | **高** | 只有“验证 Zig 能写 TSF 服务”本身是目标时才做 |

选 B 而不是 C 的核心理由：TSF 的接口定义在 `msctf.h` 里是 C++ 接口（需要 MIDL/Windows SDK 才能正确绑定），手写 14 个 vtable 等于把编译器本来能校验的东西交给运行时。而这两个方案的产物体积差不到 2 MB，用户感知为零。

#### 3.2.3 如果走 B，界面清单（也是 C 的成本清单）

| 接口 | 作用 | 备注 |
|---|---|---|
| `ITfTextInputProcessor` | 激活/停用 | 入口，必须 |
| `ITfKeyEventSink` | 按键分流 | 422 行的逻辑照搬，COM 外壳重写 |
| `ITfThreadFocusSink` | 焦点切换时清状态 | 手册记过“结束残留区间” |
| `ITfCompositionSink` | 区间被外部终止 | 现在留白（`OnCompositionTerminated` 未做） |
| `ITfEditSession` | 读写宿主文档的唯一合法通道 | 请求必须走 `RequestEditSession` |
| `ITfContext` / `ITfRange` / `ITfContextComposition` / `ITfInsertAtSelection` / `ITfContextView` | 区间、光标矩形、插入 | 光标矩形退化检测在这里 |
| `ITfKeystrokeMgr` / `ITfSource` | 挂 sink | 建议接口 |
| `ITfInputProcessorProfiles` / `ITfCategoryMgr` | 注册与类别 | 只在注册工具里用 |
| `DllGetClassObject` / `IClassFactory` | 导出 | 三个符号，别忘 `DllCanUnloadNow` |

#### 3.2.4 重写会重新踩的坑（来自手册 9.x，逐条对应）

| 手册条目 | 现象 | 重写时的对应动作 |
|---|---|---|
| 9.1 | 折叠光标的零高矩形被误判为空 / 退化角落矩形被当成有效位置 | `CaretRectSession` 的退化判定要原样搬，否则候选窗乱飘 |
| 9.2 | 类背景擦除 + 屏幕 DC 分块绘制导致闪烁 | 候选窗整窗一次 `BitBlt`，类不带背景刷 |
| 9.3 | 无音节切分导致连续拼音 0 命中、裸前缀带出整棵子树 | 切分 + MaxRecall 上限，缺一个就是卡顿 |
| 9.5 | 在 `WM_PAINT` 里再 `Invalidate` → 无限重绘 | 不要在 paint 里请求重绘 |
| 9.6 / 9.7 | composition 区间生命周期：指针复用陈旧区间；保持区间为空直到提交 | 区间对象的拥有关系要重新设计 |
| 9.9 | Home/End、Shift 中英切换与按键卡顿 | 放行规则 + 批量读库 |
| 9.10 | 扩词/排序每键批量读库 | 见 3.1.3 |

这 8 条是“钱已经花过一遍”的部分。选项 C 的成本里，至少一半是重新发现它们。

---

### 3.3 候选窗：明确不动

`CandidateWindow.cs` 431 行，是最不该碰的一块。四条理由：

1. **它在别人的进程里**：Chrome、Office、记事本各一份。任何“框架初始化”（D3D 设备、着色器编译、字体图集）都要在这个进程里付一次钱；
2. **安全桌面**：UAC 提示、登录界面这类上下文里 D3D 不可靠，GDI 永远可用；
3. **没有自己的循环**：TSF 回调跑在宿主 UI 线程，窗口靠宿主的消息泵驱动 `WM_PAINT`。MyZig 的 `App.run()` 是自建循环，硬塞进来要么两个循环打架，要么把框架拆成半个库；
4. **它是 9 行文字**：现状 0.2 ms 级，换 GPU 路径是负优化。

**可以顺手改的（低成本、纯外观）**：

| 项 | 做法 | 收益 |
|---|---|---|
| Win11 圆角 | `DwmSetWindowAttribute(hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, DWMWCP_ROUND)` | 一行，和系统输入法观感对齐 |
| 跟随系统主题 | 读 `AppsUseLightTheme` 决定两套配色 | 暗色下不再刺眼 |
| 字体 | 保持 GDI，但字体族按 `GetStockObject(DEFAULT_GUI_FONT)` 改为「微软雅黑 UI 11pt」 | 中文乘号/引号不再崩字 |

---

### 3.4 Shell → MyZig 面板：MyZig 唯一该来的地方

#### 3.4.1 现状与目标

WPF 外壳干三件事：候选列表展示、剪贴板粘贴上屏、全局热键唤起。它的历史使命是 V1 原型；TSF 跑通之后，**“上屏”已经不需要它了**，它剩下的真实价值是“能看到、能管理学习数据”。这正是面板该做的事。

| 视图 | 内容 | 数据来源 | MyZig 控件 |
|---|---|---|---|
| 概览 | 词条数、已学词数、bigram/trigram 条数、最近 7 天上屏数、衰减开关状态 | 只读 SQLite | 卡片 + 大数字 |
| 词库浏览 | 89k 词的虚拟列表 + 拼音/汉字搜索（复用面板现有的 `filter`） | `data/dict/*.tsv` | `vlist` + `textfield` |
| 学习数据 | 个人词频 Top 200、搭配 Top 100、单条删除、清空、手动衰减 | `word_freq` / `bigram` / `trigram` | `vlist` + `table` + `modal` 确认 |
| 设置 | 中英切换键、候选页大小（5/7/9）、学习开关、隐私开关 | 与 TSF 共享的配置 | `select` / `toggle` / `segmented` |
| 关于 | 版本、许可（AGPL / 词典 MIT）、数据目录 | 静态 | 文本 |

**关键点**：这个面板**不需要文件对话框、不需要多窗口、不需要透明浮层**——恰好绕开 MyZig 当前的三块短板。它只需要虚拟列表 + 输入框 + 弹窗确认，这三样 `vlist` / `textfield` / `modal` 都验过了。

#### 3.4.2 为什么值得换

| 指标 | WPF 自包含 | MyZig |
|---|---|---|
| 发布体积 | ~156 MB | <1 MB（zcat 参照 0.66 MB） |
| 启动 | 秒级（.NET 冷启动） | 毫秒级 |
| 高 DPI | WPF 自己一套 | PerMonitorV2 + 逻辑像素 |
| 主题 | 系统跟随 | 暗色一套，风格与其它自研客户端一致 |
| 依赖 | .NET 8 运行时（自包含则 156 MB） | 无 |

#### 3.4.3 与 TSF 的耦合面（只有一个，但要设计对）

面板与 TSF **只通过 SQLite 文件耦合**，不共享进程、不共享内存。约束：

- 面板对学习表**只读**；所有写入由 TSF 侧完成（避免两个写者）；
- 面板的“清空/删除/衰减”写成**请求文件**（或 SQLite `pending_ops` 表），TSF 下次激活时执行 → 避免并发写；
- 配置（页大小、切换键）放同一库的 `settings` 表，面板可写、TSF 只读，短事务即可。

如果不做这层约束，就会出现“面板正在清空，Chrome 里正好上屏一个词”的竞态——这是移植引入的**新**问题，C# 单体外壳时代不存在。

**估时**：800~1200 行 Zig，5~7 天（含 `vlist` 三列与搜索）。

---

## 4. 迁移后必须逐字对齐的行为清单

移植不是“功能差不多”，下面这些是**行为契约**，对拍脚本要覆盖：

| 编号 | 行为 | 为什么必须一致 |
|---|---|---|
| B-1 | 全拼优先，0 命中才走首字母 | 否则 `sj` 的候选集和顺序全变 |
| B-2 | 单次召回上限 300，按基础词频降序取 top-300 | 影响长前缀下的候选排名。**注意**：C# 是 Trie 深度优先收满 300 条再排序，取的是"遍历顺序前 300"；Zig 侧取的是"词频前 300"——这是**有意改进**，不是等价复现，已登记在 §9.3 |
| B-3 | 同词多读音只留第一条 | 影响 `base_freq` 取值 |
| B-4 | 排序公式五路权重与 `log10(1+n)` | 用户能感知“常用词不往前跑” |
| B-5 | 同分候选的先后顺序 | 视觉上"顺序乱跳"最招骂。C# 的 `.OrderByDescending` 依赖 Dictionary 迭代顺序，**无法逐位复现**；Zig 侧规则显式定为"基础词频降序 → 同分保持键序扫描顺序"，并在 `dict.zig` 注释里写明（见 §9.3） |
| B-6 | 切分规则：最长 6、`a/o/e` 单节、空格分段 | `xian` 到底是 `xi+an` 还是 `xian` |
| B-7 | 空 composition 时退格/回车/方向键必须放行宿主 | 不放行就是“打不了字” |
| B-8 | Ctrl/Alt 组合一律透传 | 全选/复制/粘贴被吃掉是致命 bug |
| B-9 | 上屏后清空状态机与候选窗 | 残留候选会串到下一个应用 |

对拍方法：把现有 8 个测试文件的输入输出导出成 JSON 快照（一次性脚本），Zig 侧跑同一批输入比对；再加一条“按键序列录制回放”——用 `diag/` 下现成的探针录 200 组真实击键，两边逐帧比候选文本。

---

## 5. 分阶段计划

| 阶段 | 交付物 | 验收标准 | 回滚点 | 估时 |
|---|---|---|---|---|
| **M0 基线** | 测试快照 JSON、200 组击键录制 | 快照能在 C# 侧重放通过 | 无（纯采集） | 2 天 |
| **M1 引擎只读** | `dict.zig` + `segment.zig` + `rank.zig` + CLI 对拍工具 | B-1~B-6 全绿；首键 <5 ms；内存 <40 MB | 不动现有代码 | 6~8 天 |
| **M2 引擎存储** | `store.zig` + `learn.zig`，WAL/busy_timeout | B-4/B-5 全绿；现有 sqlite 文件直接可读 | 同上 | 4~5 天 |
| **M3 C ABI 灰度** | `ai_ime_*` 导出 + C# 侧开关双跑 | 同按键序列两边候选文本 100% 一致，连跑 3 天无差异 | 一个配置项切回 C# 引擎 | 5 天 |
| **M4 面板** | MyZig `aiime-panel.exe`，五个视图 | 89k 词条滚动 60 fps；面板不写学习表；体积 <1 MB | 保留 WPF 一个版本 | 5~7 天 |
| **M5 去 .NET（可选）** | C++ + MIDL 壳 + Zig 静态链接，CI 出包 | 8 条时序坑回归全过；无 .NET 依赖 | 保留 comhost 版本 | 15~20 天 |

顺序的理由：**先拿确定性收益（引擎可测、面板减重），后碰不确定性（TSF 时序）**。M1~M3 全程不动现网输入法；M4 是纯增量；M5 才动核心链路，且此时引擎已经被对拍验证过三个月。

---

## 6. 风险登记册

| 编号 | 风险 | 影响 | 概率 | 缓解 |
|---|---|---|---|---|
| R-1 | Zig 侧重路径 panic → 崩宿主 | Chrome/Office 被带崩 | 中 | ReleaseFast + 手写边界检查 + fuzz 词典/输入 + 所有 COM 回调 `catch` |
| R-2 | 手写 COM vtable 顺序错 | 宿主进程崩溃，且难定位 | 高（仅选项 C） | 走选项 B，用 MIDL 生成；若走 C，先做 30 行最小 TIP 打样 |
| R-3 | SQLite 多进程并发写 | 学习数据丢失、按键卡顿 | 高（现存） | WAL + busy_timeout + 单写者（见 3.4.3） |
| R-4 | 按键延迟超预算 | 打字顿挫，用户直接卸载 | 中 | 三次批量查询 + 词典 mmap + 面板不做写者 |
| R-5 | 安全桌面/受限宿主 | UAC、登录界面无候选 | 低 | 候选窗保持 GDI，不在 DLL 里建 D3D |
| R-6 | 许可边界 | AGPL 传染、词典声明缺失 | 中 | 引擎与外壳同仓同协议；词典单独 `THIRD_PARTY_NOTICES`；移植文档与源码一起分发 |
| R-7 | 注册与升级 | 版本共存、卸载残留、输入法列表不刷新 | 中 | 保持 CLSID/profile GUID 不变；安装器做“先卸后装”；文档保留 `ctfmon` 重启步骤 |
| R-8 | 对拍样本不足 | 差异在真实语料里才暴露 | 中 | M0 的 200 组击键覆盖：单字、长词、首字母、混合中英、标点、退格边界 |

---

## 7. 不做什么（Non-goals）

- 不用 MyZig 画候选窗；
- 不用 MyZig 或 Zig 重写 TSF 外壳（选项 C 除外，且不作为产品路线）；
- 不改 SQLite 表结构、不改 `data/dict` 的 TSV 格式、不改 CLSID / profile GUID；
- 不在这一轮接本地小模型（`ILanguagePredictor` 只保留接口形状）；
- 不做“输入法设置向导/皮肤系统”——面板只做能看到的数据。

---

## 8. 需要你拍板的 5 件事

| # | 决策 | 选项 | 结论 |
|---|---|---|---|
| 1 | 面板范围 | 只读概览 / +词库浏览 / +学习管理 | **待定** |
| 2 | 是否去 .NET | 短期不去 / M5 去 / 现在就上 | 未定（M1~M3 不需要） |
| 3 | WPF 是否立刻删 | 保留一个版本 / 直接删 | **已定：保留到"试打页"验收后再退役** |
| 4 | 发布形态 | 安装器 / 绿色目录 | **未定**（M0 再定，见 §9.5） |
| 5 | 仓库结构 | 同仓 `zig/` 子目录 / 独立仓 | **已定：同仓 `zig/`** |

已拍板的还有两条：目标 = **能分发给别人**（所以路线必须是 M0→M5，不能停在演示）；第一步 = **直接开 Zig 引擎（M1）**，不先做 M0 快照。

---

## 9. M1 实现记录与实测（Zig 0.17.1，两轮 + dict.bin）

### 9.1 落地了什么

`zig/` 子目录，7 个源文件 + 1 个 CLI，`zig build test` **17 个单元测试全绿**：

| 文件 | 内容 | 对应 C# |
|---|---|---|
| `src/model.zig` | `Candidate` / `Source` / `InputContext.tail(n)` | `Models/Candidate.cs`、`Models/InputContext.cs` |
| `src/segment.zig` | 477 音节表二分、最长匹配、`joinKey`（`\0` 分隔） | `Composition/PinyinSegmenter.cs` |
| `src/dict.zig` | TSV 加载、`dict.bin` 打包/加载、扁平键索引（`pfx`+`key`+`base`+`idx`）、top-300 最差堆召回、热门前缀表（189 个前缀 / 220 KB） | `Dictionary/TrieDictionary.cs` |
| `src/rank.zig` | 五路权重公式，`Store` 持有 `?*Profile`（缺省即零值行为） | `Ranking/CandidateRanker.cs` |
| `src/sqlite_ro.zig` | 零依赖只读 SQLite 页解析（B-tree 遍历、溢出页、serial type） | `Store/SqliteProfileStore.cs` 的读路径 |
| `src/profile.zig` | `profile.db` → 内存哈希快照（词频 / bigram / trigram） | 同上，写入侧**未移植** |
| `src/main.zig` | CLI：`bench` / `recall` / `keys` / `span` / `pack` / `profile` / `dump` / `rank` | 无（新写的对拍/测量工具） |
| `src/capi.zig` | C ABI：`ai_ime_*` 五个导出，编成 `aiime.dll` | 无（给 WPF 壳 P/Invoke） |

产物 `zig-out/bin/aiime.exe`，ReleaseFast 下 **937 KB**（含调试信息；strip 后更小）。

### 9.2 实测数字（ReleaseFast，本机 Windows）

词典 89,582 词条 / 2.21 MB TSV。下表是**第二轮之后**的当前值：

| 阶段 | 耗时 | 说明 |
|---|---|---|
| 解析 TSV | 16~23 ms | 字段切分 + arena 复制 |
| 建索引 | 19~35 ms | 89,582 条键 ×2（全拼 + 首字母），`pfx` 打包 |
| 排序键区 | 60~86 ms | 两次 89,582 元素 `sortUnstable`（pdq） |
| 建热门前缀表 | 含在上面三项的波动里 | 189 个前缀各扫一遍区间，合计 ≈ 2 次全量遍历 |
| 合计加载 | 132~146 ms | 每次进程启动一次（C# 侧是首次按键惰性加载） |

> 历史值：首轮用 `std.mem.sort`（稳定排序）时排序占 244~258 ms、合计 340~380 ms；换 pdq 后已经降到现在的水平。上面 9.4 第 1 条保留的是"为什么最终还要靠 `dict.bin`"的推理链，不是当前数字。

召回 + 排序（200 次平均）：

| 查询 | 命中 | 键区区间 | 耗时 |
|---|---|---|---|
| `nihao` | 1 | 1 | 0.9 µs |
| `shijie` | 27 | 32 | 10 µs |
| `ceshi` | 6 | 7 | 1.6 µs |
| `a` | 300 | 875 | 480 µs |
| `zhong` | 300 | 794 | 1.0 ms |
| `w` | 300 | 3,507 | 1.6 ms |

> 这张表是**加工改造前**的基线，保留它是为了说明"首键慢"的成因；改造后的数字见 9.5，`a`/`w`/`zhong` 已压到 10~43 µs。

结论很干脆：**多字母输入是亚微秒~10 微秒级，单字母首键是 0.5~1.6 毫秒级**。首键慢不是 Zig 慢，是"从 3,500 条同前缀候选里选词频前 300"这件事本身的成本——每次替换都要一次随机访存（`entries[idx]`）+ 一次哈希（去重）+ 一次堆下沉。

### 9.3 已登记的有意偏离

1. **B-2 top-300 的选法**：C# 是 Trie 深度优先收满 300 条再排序（取"遍历顺序前 300"）；Zig 取"词频前 300"。后者对用户更好，但对拍会出现"同前缀下候选集合不同"，必须登记为差异而不是 bug。
2. **B-5 同分顺序**：C# 依赖 `Dictionary` 迭代顺序，不可复现；Zig 定为"拼音完全匹配 → 词频降序 → 短词优先 → 词条下标"，结果确定但与 C# 不一致（详见 9.5）。
3. **首字母兜底的去重集合**：用 64 KB 栈上 `FixedBufferAllocator` 的哈希表，容量不够时**静默放弃去重**（只会多几个同词候选，不会错位）。
4. **热门前缀表改变"取哪 300 条"**：命中热表时返回的是建表时算好的词频前 300，与现场扫区间得到的集合一致（同一套 `collectTopK`），所以不构成行为差异；但热表是加载期产物，若将来支持运行时增删词条，必须同步失效（M2 的 `dict.bin` 会把它固化下来，用户词条走另一条叠加路径，不回头改这里）。

### 9.4 性能上踩到的四个真坑（留给 M2）

1. `std.mem.sort` 在 0.17 是**稳定块排序**，对 40 字节结构体排 89k 元素要 240 ms；换 `std.mem.sortUnstable`（pdq）差别不大——真正的解法是 M2 的**预编译 dict.bin + mmap**，把排序彻底搬出启动路径。
2. 一开始用"降序数组插入"维护 top-300，单字母前缀下每次替换要搬 16 KB（实测 700 µs~1.5 ms）；改**最小堆**后降到 480 µs（`a`）/1.6 ms（`w`）。
3. 召回时若用 `startsWith` 逐条判断前缀，每条都要解引用键字节（随机访存）；改成**二分求 `[key, key+0xFF)` 区间**后热循环只剩浮点比较。
4. **同分比较里带字符串比较会毁掉吞吐**：词频降序之后按文本字节序兜底，看似只有"并列"才走，实际词典里几乎所有词归一化后都是 `1.0`，于是绝大多数条目都要比一遍字符串。实测 `xian` 召回 486 µs、`zhong` 452 µs，大头全在 `std.mem.lessThan`。换成"词条下标"兜底（整数比较）后降到 330/299 µs，且与键区排序 `(key, base desc, idx asc)` 完全一致，堆里可以先到先得。

### 9.5 同分规则改造 + 热门前缀表（第二轮，已落地）

**改了什么**

| 项 | 内容 | 效果 |
|---|---|---|
| 顺序键 | `better()` 改为 拼音完全匹配 → 词频降序 → 短词优先 → 词条下标 | `ni`→**你**（原来"年"）、`xian`→**先**（原来"向"）、`w`→**我**（原来"万"）、`zhong`→**中** |
| 完全匹配 | `Candidate.exact`，由"键长度 == 查询键长度"判定 | 打 `ni` 时 `ni` 的音节排在 `nian`/`nin` 等前缀扩展之前 |
| 热门前缀表 | 对 1~2 字母 + 全部长度 ≥3 的音节建表，仅当区间 > 300 条时落表 | 189 个前缀 / 56,395 槽 ≈ **220 KB**，加载期一次算好 |
| 热表编码 | `hot_idx: u32`，bit31 存 `exact` 标志，低 31 位是词条下标 | 查表即得排好序的 300 条，无需再比较 |

**实测（ReleaseFast，200 次平均，与 9.2 同机同词典）**

| 查询 | 改造前 | 改造后 | 路径 |
|---|---|---|---|
| `a` | 480 µs | 18 µs | 热表 |
| `w` | 1.6 ms | 10 µs | 热表 |
| `ni` | — | 23 µs | 热表 |
| `zhong` | 1.0 ms | 20 µs | 热表 |
| `xian` | — | 43 µs | 热表 |
| `zh` | — | 107 µs | 首字母兜底（无表，区间 251 条） |
| `nihao` / `shijie` / `ceshi` | 0.9 / 10 / 1.6 µs | 1.0 / 10 / 1.9 µs | 直接扫区间 |
| 12 条查询合计平均 | 120 µs | **21 µs** | — |

加载从 132 ms 涨到 146 ms（多出建 189 个前缀的成本，可接受；这段已经在 9.6 的 dict.bin 里整体消失）。

**还剩的两个已知弱点（都不是算法问题，是数据问题）**

1. 词频列区分度太低：`common-mit.tsv` 的 baseFreq 归一化后大量为 `1.0`，`nihao` 反而是 `0.0725`。所以"词频降序"这一条现在几乎不起作用，实际排序靠的是"完全匹配 + 短词 + 下标"。**M2 接真词频/用户词频后才会真正生效**，届时 `score` 也要把 `exact` 并进去，否则 `rank` 会把完全匹配的优先级冲掉。
2. `zh` 这类"首字母两步输入"仍走兜底扫描（107 µs）。可感知性为零（人类击键间隔 ~100 ms 量级），暂不为它建首字母热表，避免把表撑大一倍。


### 9.6 预编译词典 dict.bin（M2 第一段，已落地）

**要解决的问题**：每次进程启动都要「解析 TSV → 建索引 → 排序键区 → 建热表」，216 ms。输入法一旦装进 Chrome/Word 这些宿主进程，每个进程都要付一次；绿色分发版更是每开一次付一次。

**做法**：把这四步搬到构建期，产出一个自描述的二进制文件，运行时只做「读文件 + 把 (off,len) 改写成切片」。

```
aiime pack <词典目录|tsv> <输出.bin>
```

文件布局（小端，每段 8 字节对齐）：

| 段 | 内容 | 大小 |
|---|---|---|
| header | magic `AIZB` + 版本 + 段偏移 + 各段条数 + 总长 | 96 B |
| entries | `{w_off, w_len, py_len, ini_len, base:f64}`，word/pinyin/initials 在 pool 里紧邻 | 2.9 MB |
| full | 全拼键 `{key_off, key_len, idx}` | 1.1 MB |
| initials | 首字母键，同上 | 1.1 MB |
| syllables | 477 个音节 `{off, len}` | 3.8 KB |
| hot | 189 个热门前缀 `{key[6], len, start, count}` | 3 KB |
| hot_idx | 56,395 个 `u32`（bit31 = exact 标志） | 225 KB |
| pool | 全部字符串（word/pinyin/initials/key） | 1.5 MB |
| **合计** | | **6.76 MB** |

**几个设计取舍**

- **`pfx` 不落盘**：BinKey 存 `(key_off, key_len, idx)` 12 字节，`pfx` 加载时用 `packPfx` 重算。省 2.1 MB 文件体积，代价约 1 ms 计算。
- **字符串全部指回文件缓冲**：`readFileAlloc` 一次读进 arena，所有 `Entry.word` / `KeyItem.key` 都是这块缓冲的切片，**不做字符串拷贝**。
- **加载路径自动识别**：`Dict.open` 读前 4 字节认 magic，所以 `.bin` / `.tsv` / 目录三种入参可以混用，不依赖扩展名。
- **打包即自检**：`pack` 写完立刻回读，用 12 条默认查询逐位比对候选文本，不一致直接返回错误。

**实测（ReleaseFast，同机同词典）**

| 方案 | 读盘 | 解析 | 建索引 | 排序 | 建热表 | 物化 | 合计 |
|---|---|---|---|---|---|---|---|
| TSV 目录 | 2 ms | 15.5 ms | 84 ms | 116 ms | 含在建索引 | — | **216 ms** |
| dict.bin | 6.7 ms | — | — | — | — | 14.2 ms | **21 ms** |

约 **10 倍**。`zig build test` 13 个用例（新增「dict.bin 打包回读与 TSV 逐位一致」，逐位比对 text/pinyin/exact/base 四项）。

**还能再快，但先不做**

物化那 14 ms 里大头是「分配 11 MB 私有内存 + 首次写入触发 page fault」（约 2800 页）。真要干掉它，就得让 `entries` / `full` 直接用 mmap 里的 POD 数组、访问时现算字符串切片——**这是改数据结构，不是改加载器**，会动到召回热路径全部代码。当前 21 ms 相对 100 ms 的人类感知阈值已经很安全，且宿主进程常驻只付一次，所以记为 M3 的可选项，等 TSF 侧真接起来再按需做。

### 9.7 个人记忆：自己写一个只读 SQLite 解析器（M2 第二段，已落地）

**要解决的问题**：`rank` 里那三项（用户词频 / bigram / trigram）在 Zig 侧原本是返回 0 的桩，等于「移植完是个不会学习的输入法」。数据在 `%LOCALAPPDATA%\AiIme\profile.db`（SQLite）。

**决策：不链 SQLite**，既不静态链 sqlite3，也不去 dep 系统的 `winsqlite3.dll`（Win10 起自带，3.34.1，但接口是 WinRT 风格的 COM 导出，且不能保证每台机器都有）。自己按页格式读。

理由只有三条，但每条都成立：

1. **需求极窄**：三张表**全量读进内存**，不做 SQL、不做 WHERE、不做 JOIN、不建索引、不写。SQLite 的 90% 能力在这里是死重量。
2. **绿色单文件不许多带一个 1 MB 的 DLL**——这正是 M0 定下的分发目标，为了省 20 行解析代码去破坏它不划算。
3. **只读连接不抢锁**：C# 侧 `journal_mode` 是 delete（不是 WAL），我们在宿主进程里只 `CreateFile` 读一次、立刻关闭，不会与 WPF 壳或另一个宿主进程的写入冲突。

**做法**：不是「实现一个 SQL 查询引擎」，而是**启动时把三张表全量读进内存哈希表**，之后每次查询是哈希 O(1)，完全不碰文件。

- 复合键用 `\0` 拼接：bigram = `prev\0next`，trigram = `w1\0w2\0next`（栈上 256 字节缓冲，超长直接返回 0）。
- 支撑的页类型只有两种：`0x05`（表内部页）与 `0x0D`（表叶子页）；遇到 `0x02`/`0x0A`（索引页）报 `UnsupportedPageType`——正常库从表根页往下走不会碰到。
- 溢出页链（`readPayload`）实现了，因为长文本词条可能溢出。
- **拒绝 WAL**：文件头 `read_version == 2` 时直接报错，而不是猜。因为 WAL 库里最新数据在 `-wal` 文件，只读主库会读到旧快照。当前 C# 不用 WAL，所以这不是功能缺失，是**明确的行为边界**。
- 只读三张表**不需要** `sqlite_master` 解析：按表名在 `sqlite_master` 里找 `rootpage`，找不到就返回 `null`（全新用户还没学过任何东西，是正常状态而不是错误）。

**踩到的三个坑**

1. **`sqlite3.exe` 写中文会变成 GBK**（`你好` 写成 `C4E3BAC3`），拿它造测试库，UTF-8 字面量比对必然失败，而且报错信息完全看不出是编码问题。改用 `python.exe` + 自带 `sqlite3` 模块造库（Python 字符串必 UTF-8）。`sqlite3.exe` 只保留「只读查询 / hex 检查」用途。
2. **42,000 行读了 1,681 ms**。原因：`decode` 里每行用 `std.heap.page_allocator` 建一个 `ArrayList`——page_allocator 直通 `VirtualAlloc`，每行好几次系统调用。改成栈上 `[32]u64` serial type 数组 + 每行一次 arena 分配（arena 是 bump 指针），**1,681 ms → 40.5 ms（40 倍）**。
3. **REAL 列里的整数值是用 INTEGER 类型存的**。SQLite 的 REAL affinity 会在写入时把 `12.0` 降级成 INTEGER serial type 省空间，读取时再按列 affinity 转回 float。于是对拍时 Zig 读原始字节得 `12`、Python 读逻辑列得 `12.000000`——**同一个值，两种表示**。第一版对拍脚本因此报「不一致」，这暴露的不是解析错误而是**比对口径错了**：必须按「数值等价」比，不能按「字符串相等」比。

**实测（ReleaseFast，本机）**

| 指标 | 数值 |
|---|---|
| 小库 28 KB（8 词 / 3 bigram / 1 trigram） | 加载 **2.0 ms** |
| 大库 2.36 MB（2,000 词 / 2 万 bigram / 2 万 trigram） | 加载 **40.5 ms** |
| 单次 `wordFreq` 查询（10 万次平均） | **0.015 µs** |
| 单次 `bigramCount` 查询 | **0.054 ~ 0.070 µs** |
| 对拍 | `word_freq` 2000 行 / `bigram` 20000 行 / `trigram` 20000 行，**逐行逐列一致** |

查询比 SQLite 索引查找更快，且**在好几次击键之间都不用碰磁盘**——这是「全量入内存」这个选择换来的，代价是启动时一次性 40 ms（真实用户库远小于 2.36 MB，实际会更快）。

**端到端验证（这一步才是重点）**

`aiime rank <词典> <拼音> [profile.db] [上文词...]`

```
$ aiime rank dict.bin shijie              # 纯静态
  1. 世界   base=1.0000                     score=1.0000
  2. 时节   base=1.0000                     score=1.0000

$ aiime rank dict.bin shijie profile.db 你好   # 带个人记忆 + 上文
  1. 世界   base=1.0000 user=1.25 bg=7      score=4.8546
  2. 时节   base=1.0000 user=0.00 bg=0      score=1.0000
```

分数可手算复核：`1.0×1.0 + 2.0×1.25 + 1.5×log10(1+7) = 1.0 + 2.5 + 1.354 = 4.854`。**公式与 C# 逐项对齐，不是近似。**

**一个必须记下来的行为事实**（是 C# 的现状，不是移植引入的）

词典 base 归一化后几乎全是 1.0，而用户词频权重是 2.0——所以**一个词只要被打过 12 次，就能拿 24 分，压过任何静态词频**。上面 `wo` 的结果里「我们」以 25 分稳居第一，而「我」只有 1 分。

这不是 bug，是 C# 现有权重配置的直接后果（`WeightUserFrequency = 2.0`，且 `DecayFrequencies(0.95)` 是外部周期性调用、不是读取时衰减）。要改是**调权重/调衰减策略**，属于产品决策，与「用 Zig 还是 C#」无关，所以这里只记录、不擅自动。

### 9.8 Zig 0.17.1 的 API 变更（踩过的，直接记下来）

- `Build` 没有 `b.args` 字段了，`run` step 不能转发参数；要带参直接跑 `zig-out\bin\aiime.exe`。
- `zig build -Doptimize=ReleaseFast` 报 `invalid option: "optimize"`；现在用 `-Drelease=true`（配合 `standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseFast })`）。
- `std.ArrayListUnmanaged(T){}` 不再合法，必须 `var x: std.ArrayListUnmanaged(T) = .empty;`。
- `std.mem.trimRight` 改名 `trimEnd`；只有 `trimStart/trimEnd/trim`。
- 多行字符串字面量（`\\`）里**不能出现字面 Tab**，否则报 `string literal contains invalid byte: '\t'`。
- `Dir.writeFile(io, .{ .sub_path, .data })`、`Dir.realPath(io, buf)` 都多了一个 `io` 参数；`realPath` 返回长度而非切片。
- 返回 `alloc` 分配的切片时，别把 `ArrayList` 的 `items.len` 缩小后返回——调用方 `free` 会因"长度与分配不符"panic；用 `alloc.dupe` 给一段定长拷贝。
- `std.sort.lowerBound(T, items, ctx, cmpFn)` 的 `cmpFn` 签名是 `fn (@TypeOf(ctx), T) std.math.Order`（比较 key 与 item，不是 item 与 item）。
- `std.mem.bytesAsSlice(T, []u8)` 返回的是 `[]align(1) T`，不能直接当 `[]T` 用（`dupe` 会报 alignment 1 不能转 4）；在确认段偏移已 8 对齐的前提下用 `@alignCast`。
- `File` 有 `readPositionalAll(io, buf, offset)`，没有 `readStreamingAll`（只有 `writeStreamingAll`）；只想读文件头几个字节就用它，别为 4 字节把整个文件读进来。
- `File.createMemoryMap(io, .{ .len })` 在 0.17 可用（`MemoryMap.memory` 是 `[]align(page_size_min) u8`，用完要 `destroy(io)`），但本轮没用它——见 9.6 末尾的理由。

---

### 9.9 C ABI：`aiime.dll`（M2 收尾，已落地）

**这一层的目的只有一个**：让移植后的引擎第一次跑在真产品里。设计上有一条硬约束——
**任何路径都不许把宿主进程带崩**。Zig 的 panic 在 ReleaseFast 下是 abort，等于 Chrome/Word 一起死。

导出八个函数（学习三兄弟见 §9.12）：

| 函数 | 签名 | 说明 |
|---|---|---|
| `ai_ime_version` | `() u32` | 高位 major、低 16 位 build，壳启动时比对，防错配 |
| `ai_ime_open` | `(dict_path, profile_path) ?*anyopaque` | `profile_path` 传空串即"无个人记忆" |
| `ai_ime_close` | `(h) void` | |
| `ai_ime_recall` | `(h, pinyin, prev, max) ?[*:0]u8` | 返回 JSON 数组，`prev` 用 `\|` 分隔上文词 |
| `ai_ime_free` | `(s) void` | |
| `ai_ime_learn` | `(h, word, delta) i32` | 词频 +delta，只改内存快照 |
| `ai_ime_learn_bigram` | `(h, prev, next) i32` | |
| `ai_ime_learn_trigram` | `(h, w1, w2, next) i32` | |

往返格式：

```json
[{"t":"你好","p":"ni hao","s":7.0725,"e":true,"b":0.0725}, …]
```

`e` = 拼音完全匹配（对应 `Candidate.exact`），`s` = 最终分数，`b` = 基础词频（让
C# 的 `Candidate` 能保真还原，双跑对拍才比得动）。

**四个工程决定**

1. **返回值自带长度前缀**：Zig 分配时在数据前面藏 8 字节长度，`ai_ime_free` 精确 free。
   调用方不需要先问长度，也不会因为猜错长度而读越界——比"调用方传缓冲区 + 传容量"少一类 bug。
2. **错误用 threadlocal 缓冲区**：DLL 会被多个宿主线程同时调（TSF 的 `ActivateEx` / `OnKeyDown`
   不保证同线程），一条全局错误串会让 A 线程读到 B 线程的失败原因。而且 `@errorName` 是运行时值，
   没法像普通字符串那样在编译期拼接。
3. **个人记忆加载失败要降级，不能 open 失败**：`profile.db` 坏了、被锁了、是旧版本，
   都不该让输入法起不来——记一条 `ai_ime_last_error` 然后当"没学过"跑。这是产品行为，不是容错美化的说法。
4. **不链 libc**：DLL 只依赖 kernel32/ntdll，目标机不需要装 VC++ 运行库。这是"绿色单文件"的前提，
   也是 M0 定下的分发目标。

**实测（ReleaseFast，`zig-out\bin\aiime.dll` = 911 KB）**

用真正的 Windows DLL 加载 + P/Invoke 跑通（`testdata/dll_smoke.ps1`，走 `pwsh`，
Windows PowerShell 5.1 读 UTF-8 无 BOM 脚本会把中文和引号一起搞坏）：

| 项 | 值 |
|---|---|
| `ai_ime_version` | `0x00010001`（abi 1.1） |
| `open`（6.76 MB dict.bin + 记忆库） | 88.9 ms |
| 首次 `recall` | 35.9 ms（arena 首次触碰 + 300 候选堆） |
| 稳态单次 `recall` | 245~620 µs |
| 1000 次连续 `recall` 平均 | **56.6 µs**（含 P/Invoke 与 JSON 序列化） |

分数与 CLI 完全一致（`nihao` → 7.0725、`shijie` + 上文「你好」→ 4.8546、`wo` → 25.0），
说明 C ABI 层没有引入任何语义漂移。

**还没做的**：`profile.db` 的**写入**（learn）没有过 C ABI。当前 DLL 是只读的——
读得到个人记忆，学不到新东西。写路径要么留在 C#（`SqliteProfileStore` 不动），
要么下一步补 `ai_ime_learn`，取决于 M3 灰度时引擎归谁。

### 9.10 接进 WPF 壳：`AIIME_ENGINE=zig`（M3 前半，已落地）

**接线只有三处改动**，`MainWindow` 的界面与交互一行没动：

| 位置 | 改动 |
|---|---|
| `EngineFactory` | 读环境变量 `AIIME_ENGINE`，`zig` 走 DLL，其余走原 C#；两套装配返回同一个 `EngineBundle` |
| `IPinyinEngine`（新接口） | `Recall(pinyin, context, max)`——一次调用完成召回+排序 |
| `MainWindow.RefreshCandidates` | 按 `_dictionary is IPinyinEngine` 分流 |

**为什么需要新接口**：`IPinyinDictionary.Recall(string)` 只传拼音，而上文（bigram/trigram）在
`InputContext` 里、是排序时才有的东西。Zig 的排序在引擎内部，拿不到上文就等于放弃上下文分。
所以给它一条独立入口，而不是把上下文塞进词典接口（那会把 `TrieDictionary` 也拖下水）。

**`PassThroughRanker` 是必需的，不是凑数**：`CandidateRanker.Rank` 是 `virtual`，覆写后原样返回。
如果漏了它、让外壳继续调基类，C# 会用自己那套权重把 Zig 算出来的分数**再算一遍**——
上文的 bigram 分没了，用户词频也从 Zig 的内存快照退回 C# 的 SQLite 查询，等于白接。

**双跑对拍（`tests/AiIme.EngineCompare`）**：同一批拼音分别喂两个引擎，比较前 10 个候选，退出码可挂 CI。

```
12 条查询，8 条有差异
✗ a      C#: 啊 爱 爱面子 按 按照 安全 安 …      Zig: 啊 按 爱 凹 按照 哀求 挨打 …
✗ n      C#: 农村 农民 农业 女 女孩儿 呢 …        Zig: 年 你 那 能 内 呢 女 …
✓ nihao ✓ nihaoma ✓ ceshi ✓ shurufa
✗ shijie C#: 世界 世界杯 世界各地 使节 …          Zig: 世界 时节 世界观 世界级 …
```

**这不是移植缺陷，是同分规则的差异**：C# 侧 `OrderByDescending(Score)`，而词典 base 归一化后
几乎全是 1.0，于是排序退化成"词典迭代顺序"（不可复现）。Zig 侧改成了四级全序
（exact → base 降序 → 短词优先 → 词条下标），所以结果稳定但不同。

**这条差异必须由产品决定，不能由实现顺手决定**，两个选项：

- **A. 把规则搬回 C#**：`CandidateRanker` 也改成四级全序。好处是两条路输出一致、可以逐字对拍；
  代价是改了现网行为（用户已经习惯的候选顺序会变）。
- **B. 接受差异**：Zig 上路后排序本来就要变，把它当作一次"排序改进"发版说明。
  代价是 M3 的"100% 一致"验收标准要作废，改成"人工抽检 + 已知差异清单"。

建议 A：真正的输入法不该有"不可复现的排序"，而且这一步做完，双跑就从"看差异"变成"守一致"，
后面接 TSF 才有回归基线。

### 9.11 走 A：四级全序搬回 C#，双跑 12/12 一致（已落地）

改动三处，都在 C# 侧，Zig 一行没动：

| 位置 | 内容 |
|---|---|
| `Candidate` | 新增 `Exact` / `Initials` / `EntryIndex`，以及静态 `CompareKey`（四级全序） |
| `TrieDictionary.Recall` | 召回后先算 exact、按 `CompareKey` 排、再截断 300；补 `EntryIndex`（= TSV 行号） |
| `CandidateRanker.Rank` | `OrderByDescending(Score)` → 先按分数降序、同分再走 `CompareKey` |

**额外挖出一个真问题：两个词库的重复词条口径不一致。**

`common-mit.tsv`（78,204 条）和 `hsk-basic.tsv`（11,378 条）有重叠，同一词的词频还不一样：

```
世界杯    MIT 1650        HSK 8383
时节      MIT 494         HSK 15011
世界      MIT 3.44e4      HSK 238
```

原 C# 的做法是"先读到的那条赢"（`Insert` 里的同词去重），于是**结果取决于文件读取顺序**；
Zig 侧按 key + base 降序取第一条，于是"词频大的赢"。两边各有各的理，但对不上。

现在 C# 在建树**之前**统一去重：同一 (词, 拼音) 只留一条，取词频最大的（同频取先出现的）。
这样 `EntryIndex` 也自然取到"高频那条的行号"，与 Zig 的 `idx` 一致——
同分候选的第四级（序号）才能对得上。

**对拍结果：12/12 全一致，退出码 0。**

```
✓ a  ✓ n  ✓ ni  ✓ nihao  ✓ nihaoma  ✓ shijie
✓ zh ✓ zhong ✓ xian ✓ w ✓ ceshi ✓ shurufa
全部 12 条一致 ✅
```

顺带补了 4 个单测守这条契约（重复词取高频、同分短词优先、同分精确匹配优先、召回结果满足全序），
单测 **49/49 通过**；壳 Release 构建 0 警告。

**已知限制（试打页阶段，已在 §9.12 解决）**：Zig 侧在 `open` 时把 `profile.db` 读成内存快照，
而学习写入仍在 C#（`SqliteProfileStore`）。所以那时**本次会话新学的词要重启才生效**。
解决方式见下一节：C 侧补 `ai_ime_learn*`，由 C# 在写盘成功后同步内存快照。

### 9.12 学习闭环：写盘仍归 C#，C 侧只收增量

目标是把"新学的词要重启才生效"这条干掉，同时**不**在 C 侧实现 SQLite 写。理由：

- 磁盘只能有一个写者。两个连接对同一页做 B-tree 修改，在没有 WAL、没有 `busy_timeout`
  的情况下必然互相踩（这也是 §9.7 选"只读解析器"的同一个理由）；
- `HabitLearner.Decay` 是对 `word_freq` 整体乘 0.95 的批量操作，那是 SQL 层面的事，
  C 侧不该去模拟；
- 学习本身还要区分"普通上屏 1.0 / 手动纠正 2.0"，这套语义已经在 C# 里了。

所以约定是：**C# 写盘成功 → 把同一份增量告诉 C 侧 → C 侧只改内存快照**。
进程重启时 C 侧再从盘上全量读一次，快照自然对齐。

| 层 | 改动 |
|---|---|
| `profile.zig` | `bumpWord/bumpBigram/bumpTrigram`：存量项原地加，新项在 arena 里建（键要 dupe，不能指向调用方缓冲） |
| `capi.zig` | 三个导出 `ai_ime_learn / ai_ime_learn_bigram / ai_ime_learn_trigram`，返回 1/0；ABI 升到 **1.2** |
| `capi.zig` | 句柄里加 `std.Io.Mutex`，**召回与学习都串行化**——快照是可变哈希表，TSF 的调用线程不保证唯一，一边 rehash 一边读就是 use-after-free |
| `ILearnSink`（新） | `HabitLearner` 的可选旁路：`OnWordFrequency / OnBigram / OnTrigram` |
| `ZigEngine` / `ZigDictionary` | P/Invoke 三个新导出；`ZigDictionary` 实现 `ILearnSink` |
| `EngineFactory` | Zig 模式 `new HabitLearner(store, dictionary)`，C# 模式不传 sink |

**实测（`testdata/learn_smoke.ps1`，真 DLL + P/Invoke）**：

```
学之前 shijie → 世界 时节 世界观
学之后 shijie → 世界杯 世界 时节        ← 同一次打开，没有重启
✓ 词频学习同会话生效
✓ ngram 学习进入打分（世界杯 score 41.2898 = 0.8383 + 2.0×20 + 1.5×log10(1+20) + …）
✓ 无记忆库时返回 0 并留错误信息：没有个人记忆库（以纯词典模式打开）
```

注意第三条：**没有记忆库时"学习"要安静地失败**（返回 0 + `last_error`），
而不是崩、也不该让调用方以为写成功了——纯词典模式（`profile_path` 传空）本来就是合法的用法。

单测：Zig 18/18（新增 1 条 bump 用例）、C# 50/50（新增 1 条 sink 镜像用例），
双跑对拍仍 12/12 一致。

### 9.13 TSF 侧接线：引擎切换、上下文补齐、分支收口

TSF 早就在用 `EngineFactory`，所以"切引擎"本身不用改。真正缺的是三件别的事：

**① 宿主进程里怎么切？——配置文件，不能用环境变量**

TSF 是被宿主（explorer / chrome / Word）加载的，环境变量得改到**每个宿主进程**身上去，
不现实。于是加了 `%LOCALAPPDATA%\AiIme\engine.txt`，内容 `zig` 或 `cs`，优先级：

```
AIIME_ENGINE 环境变量  >  engine.txt  >  默认 C#
```

试打页是独立进程，用环境变量；装进系统后用配置文件。回退只需把文件内容改成 `cs`（或删掉）。

**② 分叉不该写在两个外壳里——`CandidatePipeline`**

`is IPinyinEngine ? 一次调用 : Recall + Rank` 这个判断原来在 WPF 的 `MainWindow` 和 TSF 的
`CompositionState` 里各写一遍。漏一处就会出现"某个宿主里 bigram 分没生效"这种极难查的差异。
现在收进 `CandidatePipeline.Query(pinyin, context, max)`，两个外壳都只调它。

**③ TSF 从来没传过上下文——bigram/trigram 是死的**

`KeyEventSink` 里 `Append()` / `Backspace()` 都是空上下文调的，`_committedWords` 只在
`RecordCommit` 时用了一次。也就是说：**学习一直在写 ngram，分数里却从来没读到过**。
Zig 路上这个洞格外明显——排序全在 C 侧，不给上下文就只剩基础词频。

补上 `BuildContext()`（最近已上屏词 + 会话内词），`Append`/`Backspace` 都带上；
`_committedWords` 超过 64 条就裁掉头部（会话内上浮只关心"最近出现过"）。

**顺带**：`AiIme.Tsf.csproj` 加了两条条件拷贝，把 `aiime.dll` 与 `dict.bin` 放到 comhost 旁边
（存在才拷，没装 Zig 的机器照样能出包）。

**验证（`tests/AiIme.Smoke`，在 TSF 产物目录形态下跑）**

```
模式原值 : cs → 引擎 C#（Trie）      召回 shijie: 世界 时节 世界观 世界级 世界杯 …
模式原值 : zig → 引擎 Zig（aiime.dll） 召回 shijie: 世界杯 世界 时节 世界观 世界级

学习后世界杯: score=8.8383 rank=1（学之前 4.8383）
```

最后一行是个意外的交叉验证：两个引擎读**同一个** `profile.db`、用**同一套权重**，
同一句话算出来的分数一分不差（C# 侧学到 2.0 → 4.8383，Zig 侧再加 2.0 → 8.8383）。
顺带把 `aiime-compare` 也改成"两边共用一个记忆库"，否则比出来的差异是输入没对齐，
不是引擎差异——换成一个非空 profile.db 后仍 **12/12 一致**。

**还没做的**：真正装进系统。`AiIme.Tsf.RegisterTool.exe register` 要写 HKLM + 注册 TSF profile，
必须管理员权限，而且会改用户的输入法列表，所以这一步留给人工确认后再执行。

### 9.14 装进系统：注册实录与两个坑

管理员跑 `AiIme.Tsf.RegisterTool.exe register`，成功时写三处：

```
HKLM\SOFTWARE\Classes\CLSID\{8f3c2a10-…}\InprocServer32
    (默认)        = …\AiIme.Tsf.comhost.dll
    ThreadingModel = Both
HKLM\SOFTWARE\Microsoft\CTF\TIP\{8f3c2a10-…}\LanguageProfile\0x00000804\{9a1c7d42-…}
    Description = ai-input 拼音      Enable = 1
TF_CreateCategoryMgr → RegisterCategory(TFCAT_TIP_KEYBOARD)
```

**坑一：注册工具必须站在"有引擎的目录"里跑**

工具用 `AppContext.BaseDirectory` 找 comhost。第一次我从 RegisterTool 自己的输出目录
（`…\AiIme.Tsf.RegisterTool\bin\…\win-x64\`）跑，注册是成功了，但 `InprocServer32` 就指向了
那个目录——而它里面**没有** `aiime.dll` 和 `dict.bin`（`RegisterTool` 只引用 TSF 项目，不复制引擎）。
结果就是装了个只能走 C# 引擎的壳，或者更糟：comhost 旁边缺 `aiime.dll`，Zig 模式直接加载失败。

正确做法：把 `AiIme.Tsf.RegisterTool.{exe,dll,deps.json,runtimeconfig.json}` 拷进
`src\AiIme.Tsf\bin\Release\net8.0-windows\win-x64\`（comhost + 引擎 + 词典都在这），在那里注册。

**坑二：宿主进程找不到 .NET（`0x80008083`）**

本机的 .NET 8 是 zip 解压到 `D:\tools\dotnet` 的，没有机器级注册。comhost 被宿主加载时，
由内嵌的 `nethost` 去找 `hostfxr`，顺序是：

```
DOTNET_ROOT 环境变量  →  HKLM\SOFTWARE\dotnet\Setup\InstalledVersions\x64\InstallLocation  →  C:\Program Files\dotnet
```

关键点：**comhost 读的是注册表的 32 位视图**。我在 64 位视图下写 `InstallLocation`，
`COREHOST_TRACE=1` 显示它压根没认，回落到 `C:\Program Files\dotnet`（不存在）→ `0x80008083`
（hostfxr 找不到/加载不了）。补写 `HKLM\SOFTWARE\WOW6432Node\dotnet\Setup\InstalledVersions\x64\InstallLocation`
之后，清空 `DOTNET_ROOT` 也能起来了。

**验证手段（可复现，不依赖 GUI）**

用 Windows PowerShell 5.1（跑在 .NET Framework 上，跟我们的托管代码毫无关系）去
`CoCreateInstance` 这个 CLSID：

```powershell
$t = [type]::GetTypeFromCLSID('{8f3c2a10-7d44-4c9b-9e2a-1b6d5a7c8f90}')
[Activator]::CreateInstance($t)   # 拿到 System.__ComObject 即全链路通
```

成功说明 `comhost → hostfxr → CoreCLR → 我们的类工厂`在"任意宿主"里都能走通。
失败就开 `COREHOST_TRACE=1` + `COREHOST_TRACEFILE=<路径>`，trace 会直说它去了哪个根路径找。

**对路线的意义**

这条证实了一件必须写进结论的事：**TSF + comhost 的形态，要求目标机器装 .NET 8 桌面运行时**
（或等价的注册项）。也就是说"能分发给别人"这个核心目标，在 M5 之前只能是
"带 .NET 8 运行时依赖的分发"。

这正是 Zig 这条路最终要吃掉的东西：M5 把壳也搬走之后，分发物里不再有 `AiIme.Tsf.dll` /
`comhost.dll` / `.deps.json` / `.runtimeconfig.json`，只剩一个 `aiime.dll` 和宿主侧的少量粘合代码。
到那时"装个输入法"才真的等于"解压 + 注册"。

### 9.15 便携版：一次 UAC，之后免维护

用户要的是"便携"。先把话说清楚：**TSF 输入法做不到双击即用**，它靠注册表里的 CLSID 和语言
profile 被系统发现，没有"从目录里加载"这回事。所以便携能争取的是：目录自包含、只写用户级键、
一条命令装、一条命令卸、换目录只改一处。

**实测：一半能 per-user，一半不能**

| 测什么 | 做法 | 结果 |
|---|---|---|
| COM 类注册 | 删掉 `HKLM\...\Classes\CLSID\{…}`，只留 `HKCU\Software\Classes\CLSID\{…}`，用 PowerShell 5.1 的 `CoCreateInstance` | **成功**。per-user 完全够，不需要管理员 |
| TIP profile | 删掉 `HKLM\...\CTF\TIP\{…}`，在 `HKCU\...\CTF\TIP\{…}` 建同结构（Description+Enable），用 `GetLanguageProfileDescription` 探针查 | **失败 E_FAIL**；机器级那份在时探针返回 `"ai-input 拼音"` |

旁证：本机微软拼音是 HKLM 定义 profile、HKCU 只存 `Enable=1`。HKCU 那份管的是"这个用户启没启用"，
不管"这个输入法是什么"。

结论：

```
一次性（要一次 UAC）  HKLM\...\CTF\TIP\{CLSID}\LanguageProfile\0x00000804\{PROFILE}  +  Category
之后永久（零权限）    HKCU\Software\Classes\CLSID\{CLSID}\InprocServer32 → 当前目录
```

**任何 TSF 输入法都躲不开这一次提权**，跟壳用什么语言无关。便携 ≠ 零安装，等于"一次 UAC + 之后免维护"。

**数据也要跟着走**

`EngineFactory.AppDataDirectory` 改成三档：

```
AIIME_HOME 环境变量  >  程序目录下有 portable.txt 就写程序目录  >  默认 %LOCALAPPDATA%\AiIme
```

用显式标记文件而不是"有 profile.db 就算便携"：安装版目录被误拷不会突然换数据家，便携包首发时
也还没有 profile.db。顺手把 `SqliteProfileStore` / `ShellLog` / `TsfDebugLog` 全部改成走这个目录，
之前是各自拼 `%LOCALAPPDATA%\AiIme`——四处独立，改一处就会漏三处。

`ModuleDirectory()` 用 `typeof(EngineFactory).Assembly.Location`，不用 `Environment.ProcessPath`：
TSF 是被宿主加载的，后者拿到的是 `notepad.exe` 的目录。

**四个脚本（`scripts\`，随包分发）**

| 脚本 | 干什么 | 权限 |
|---|---|---|
| `install.ps1` | 查文件 → 查 .NET 8 桌面运行时 → 写 `portable.txt`（可选写 `engine.txt`）→ 写 HKCU 类注册 → 缺机器级 profile 才提权一次 | 末步一次 UAC |
| `uninstall.ps1` | 删 HKCU 类注册 → 提权删 HKLM profile/类别/CLSID → `-PurgeData` 才动数据 | 末步一次 UAC |
| `relocate.ps1` | 把 HKCU 的 `InprocServer32` 重指到"脚本所在包"的当前路径 | 无 |
| `selftest.ps1` | 六项：位数 / 文件 / 运行时可达性 / 注册表 / **探针问一次系统** / 引擎与文件对应 | 无 |

`selftest` 里唯一"真的问了系统"的是那个探针（`ITfInputProcessorProfiles::GetLanguageProfileDescription`），
其余都是看现场。它比"看键在不在"强的地方：key 在但系统不认（比如缺类别、profile 结构不对），只有它能发现。

**验证记录**

```
install.ps1 (首次)            文件/运行时/portable.txt/HKCU/机器级 五项 OK
install.ps1 -EngineMode zig   同上，engine.txt 落到包内
selftest.ps1                  [1]~[6] 全 PASS，探针"系统认得: ai-input 拼音"
uninstall.ps1                 HKCU 删；HKLM TIP/类别/CLSID 全删；数据保留 ✓
install.ps1（重装）            三项键全部恢复，selftest 仍全 PASS
relocate.ps1（拷到另一目录）    旧→新指向正确，新目录 selftest 仍全 PASS
AiIme.Smoke（在新目录跑）       mode=zig、引擎=Zig、召回正常、学习生效；
                              profile.db 落在该目录内，%LOCALAPPDATA% 那份 LastWriteTime 未变
C# 单测                        50/50
```

最后一行是这次改动的关键证明：**数据真的跟着目录走了**，不是只改了个路径常量。

**踩到的坑**

- 脚本必须存成 **UTF-8 BOM**。Windows PowerShell 5.1 读无 BOM 的 UTF-8 会把中文和引号搞坏。
- `selftest` 的"数据目录"必须用**和运行时同一套规则**算，否则它读的 `engine.txt` 不是引擎读的那个
  （第一版就报了"模式=zig、来源=%LOCALAPPDATA%"，而包内其实没有 engine.txt，是假绿灯）。
- 清理测试键时别用 `Remove-Item HKCU:\...\CTF\TIP -Recurse`：那棵树里还有**微软拼音**的 `Enable`，
  会一起删掉。要删就删自己那个 CLSID 子键。
- 删 HKLM CLSID 之前先 `reg export` 备份，这台机器上就是这么来回的。

## 附：一图流
```
宿主进程（Chrome / Word …）
├─ AiIme.Tsf（不变，C# 或未来的 C++ 壳）
│   ├─ KeyEventSink ──────────┐ 按键
│   ├─ EditSession ───────────┤ 读写文档
│   └─ CandidateWindow（GDI，不变）
└─ 引擎（M3 起可切 Zig）
    ├─ dict（排序数组 + mmap）
    ├─ segment / composition / rank
    └─ store（SQLite + WAL）──┐
                              │ 只通过库文件耦合
独立进程 aiime-panel.exe（MyZig）│
    └─ 概览 / 词库 / 学习 / 设置 ┘（只读，写操作走 pending_ops）
```
