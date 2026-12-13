"""生成 Zig 侧 SQLite 只读解析器的对拍数据库。

必须用 Python 建库而不是 sqlite3.exe：后者按控制台代码页（GBK）解释命令行参数，
写进去的中文不是 UTF-8，而真实 .NET 写入的一定是 UTF-8。

用法：
    python make_db.py            # 小库（单元测试用，testdata/profile.db）
    python make_db.py big        # 大库（性能对拍用，testdata/profile_big.db）
"""

import os
import sqlite3
import sys

HERE = os.path.dirname(os.path.abspath(__file__))

SCHEMA = """
CREATE TABLE IF NOT EXISTS word_freq (
    word       TEXT PRIMARY KEY,
    freq       REAL NOT NULL DEFAULT 0,
    updated_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS bigram (
    prev  TEXT NOT NULL,
    next  TEXT NOT NULL,
    count INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (prev, next)
);
CREATE TABLE IF NOT EXISTS trigram (
    w1    TEXT NOT NULL,
    w2    TEXT NOT NULL,
    next  TEXT NOT NULL,
    count INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (w1, w2, next)
);
"""

SMALL_WORDS = [
    ("你好", 3.5),
    ("世界", 1.25),
    ("我们", 12.0),
    ("输入法", 0.5),
    # 边界：空串以外的最短词、带空格、带标点、emoji（4 字节 UTF-8）
    ("的", 99.0),
    ("哈 哈", 0.125),
    ("，", 2.0),
    ("😀", 1.0),
]

SMALL_BIGRAMS = [
    ("你好", "世界", 7),
    ("我们", "是", 3),
    ("你", "好", 1),
]

SMALL_TRIGRAMS = [
    ("我们", "是", "中国人", 2),
]


def build(path: str, big: bool) -> None:
    if os.path.exists(path):
        os.remove(path)
    con = sqlite3.connect(path)
    try:
        con.executescript(SCHEMA)
        if not big:
            con.executemany(
                "INSERT INTO word_freq VALUES (?,?,?)",
                [(w, f, "2026-12-13T10:00:00.0000000+00:00") for w, f in SMALL_WORDS],
            )
            con.executemany("INSERT INTO bigram VALUES (?,?,?)", SMALL_BIGRAMS)
            con.executemany("INSERT INTO trigram VALUES (?,?,?,?)", SMALL_TRIGRAMS)
        else:
            con.executemany(
                "INSERT INTO word_freq VALUES (?,?,?)",
                [(f"词{i}", float(i) / 7.0, "2026-12-13T10:00:00.0000000+00:00") for i in range(2000)],
            )
            con.executemany(
                "INSERT INTO bigram VALUES (?,?,?)",
                [(f"词{i}", f"词{(i + 1) % 2000}", i % 13) for i in range(20000)],
            )
            con.executemany(
                "INSERT INTO trigram VALUES (?,?,?,?)",
                [(f"词{i}", f"词{(i + 1) % 2000}", f"词{(i + 2) % 2000}", i % 7) for i in range(20000)],
            )
        con.commit()
    finally:
        con.close()

    size = os.path.getsize(path)
    con = sqlite3.connect(path)
    counts = {
        t: con.execute(f"SELECT count(*) FROM {t}").fetchone()[0]
        for t in ("word_freq", "bigram", "trigram")
    }
    con.close()
    print(f"{os.path.basename(path)}: {size} 字节, {counts}")


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "big":
        build(os.path.join(HERE, "profile_big.db"), True)
    else:
        build(os.path.join(HERE, "profile.db"), False)
