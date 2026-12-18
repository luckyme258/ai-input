# -*- coding: utf-8 -*-
"""语料自检：每条样本的「拼音串」能不能拼出「期望文本」。

从 data/dict 建两份表：
  · 单字 → {读音}
  · 词条 → {读音串}（多字词也收，不然「音乐」这种只靠单字拼不出来会误报）
然后对每条样本做 DP，判断拼音串能否由期望文本的某个读音组合得到。

简拼（`nh`=你好、`tq`=天气）本来就不是全拼，单独走一条「首字母 DP」判据，
判成简拼就跳过，不当作错误 —— 否则 8 条简拼样本会被当成语料写错。

用法：python eval/corpus_check.py eval/corpus-26.tsv
"""
import os, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DICT = os.path.join(ROOT, "data", "dict")


def load_tables():
    words, chars = {}, {}
    for fn in sorted(os.listdir(DICT)):
        if not fn.endswith(".tsv"):
            continue
        with open(os.path.join(DICT, fn), encoding="utf-8") as fh:
            for line in fh:
                p = line.rstrip("\n").split("\t")
                if len(p) < 2:
                    continue
                w, py = p[0], p[1].replace(" ", "")
                if not w or not py:
                    continue
                words.setdefault(w, set()).add(py)
                if len(w) == 1:
                    chars.setdefault(w, set()).add(py)
    return words, chars


def dp(chars, py, table, initials_only=False):
    """chars 逐字推进；initials_only=True 时每个字只吃 1 个字母（首字母 DP）。"""
    reach = {0}
    for ch in chars:
        opts = table.get(ch)
        if not opts:
            return None
        nxt = set()
        for pos in reach:
            for cand in opts:
                c = cand if not initials_only else cand[:1]
                if py.startswith(c, pos):
                    nxt.add(pos + len(c))
        if not nxt:
            return False
        reach = nxt
    return len(py) in reach


def dp_word(text, py, words, chars):
    """允许整词匹配的 DP（处理「音乐」这类需要多字词读音的样本）。"""
    n = len(text)
    reach = {0}
    for j in range(n):
        if j not in reach:
            continue
        for k in range(j + 1, n + 1):
            frag = text[j:k]
            opts = words.get(frag) or (chars.get(frag) if k == j + 1 else None)
            if not opts:
                continue
            for cand in opts:
                if py.startswith(cand, reach_at(reach, j)):
                    pass
            # 见下方按位置推进的写法
        # 说明：这里需要按「到达 j 的每个拼音位置」分别推进，改写为下面函数
    return None


def reach_at(reach, j):
    return 0


def ok_text(text, py, words, chars):
    """reach[j] = 到达文本第 j 个字时，所有可能的拼音位置集合。"""
    n = len(text)
    reach = [set() for _ in range(n + 1)]
    reach[0] = {0}
    for j in range(n):
        if not reach[j]:
            continue
        for k in range(j + 1, n + 1):
            frag = text[j:k]
            opts = words.get(frag)
            if not opts and k == j + 1:
                opts = chars.get(frag)
            if not opts:
                continue
            for pos in reach[j]:
                for cand in opts:
                    if py.startswith(cand, pos):
                        reach[k].add(pos + len(cand))
    return len(py) in reach[n]


def main(path):
    words, chars = load_tables()
    bad, initials, total = [], 0, 0
    with open(path, encoding="utf-8") as fh:
        for ln, raw in enumerate(fh, 1):
            line = raw.rstrip("\n").rstrip("\r")
            if not line.strip() or line.startswith("#"):
                continue
            f = line.split("\t")
            if len(f) < 2:
                continue
            py, exp = f[0].strip(), f[1].strip()
            if not py or not exp:
                continue
            total += 1
            if any(c.isdigit() for c in py):
                continue  # 混排样本（sj2）另行处理
            if ok_text(exp, py, words, chars):
                continue
            if dp(exp, py, chars, initials_only=True):
                initials += 1
                continue
            bad.append((ln, py, exp))

    print("样本 %d 条｜简拼 %d 条（跳过）｜拼音拼不出期望文本 %d 条" % (total, initials, len(bad)))
    for ln, py, exp in bad:
        print("  L%-4d %-30s %s" % (ln, py, exp))


if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else os.path.join(ROOT, "eval", "corpus-26.tsv"))
