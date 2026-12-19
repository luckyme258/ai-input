# -*- coding: utf-8 -*-
"""统计 T9「混合数字模式」索引的规模：每个词有 2^k 种打法（k=音节数），
我们到底要存多少条、多大。用来给 dict 格式 v2 定方案，不猜。"""
import sys, os, collections

D = r"D:\codes\ai-input\data\dict"

def load():
    rows = []
    for name in ("common-mit.tsv", "hsk-basic.tsv"):
        p = os.path.join(D, name)
        with open(p, encoding="utf-8") as f:
            for line in f:
                cols = line.rstrip("\n").split("\t")
                if len(cols) < 2:
                    continue
                w, py = cols[0], cols[1]
                if not w or not py:
                    continue
                syls = py.split()
                if not syls or any((not s) for s in syls):
                    continue
                rows.append((w, syls))
    return rows

def digits_of(s):
    m = {}
    for ch in "abc": m[ch] = "2"
    for ch in "def": m[ch] = "3"
    for ch in "ghi": m[ch] = "4"
    for ch in "jkl": m[ch] = "5"
    for ch in "mno": m[ch] = "6"
    for ch in "pqrs": m[ch] = "7"
    for ch in "tuv": m[ch] = "8"
    for ch in "wxyz": m[ch] = "9"
    return "".join(m.get(c, "?") for c in s)

rows = load()
print("词条数:", len(rows))

dist = collections.Counter()
total_pat = 0
total_bytes = 0
cap3_pat = 0
for w, syls in rows:
    k = len(syls)
    dist[k] += 1
    pat = 2 ** k if k <= 8 else 2 ** 8
    total_pat += pat
    # 混合模式下每条模式的数字长度：每音节 1 位（首字母）或 len 位（全拼），取均值
    full = [digits_of(s) for s in syls]
    avg_len = sum((1 + len(d)) / 2.0 for d in full)
    total_bytes += pat * (avg_len + 4)  # 数字串 + idx(4B) 粗估
    if k <= 3:
        cap3_pat += pat

print("音节数分布:", dict(sorted(dist.items())))
print("混合模式总条数: %d (%.1f 条/词)" % (total_pat, total_pat / len(rows)))
print("若只做 k<=3: %d 条 (覆盖 %.1f%% 词条)" % (cap3_pat, 100.0 * sum(v for k, v in dist.items() if k <= 3) / len(rows)))
print("粗估索引体积: %.1f MB" % (total_bytes / 1e6))
