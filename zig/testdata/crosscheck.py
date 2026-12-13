"""交叉验证：Zig 的只读 SQLite 解析结果 vs Python(sqlite3 官方实现) 的查询结果。

比的是「同一份 .db，两边逐行逐列完全一致」，不是抽样。任何编码/整数符号/
浮点格式化/溢出页的错误都会在这里暴露。

用法：
    python crosscheck.py testdata/profile.db
    python crosscheck.py testdata/profile_big.db
"""

import math
import os
import sqlite3
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
EXE = os.path.join(HERE, "..", "zig-out", "bin", "aiime.exe")
TABLES = ("word_freq", "bigram", "trigram")


def fmt(v):
    if v is None:
        return "NULL"
    if isinstance(v, bytes):
        return f"<blob {len(v)}>"
    if isinstance(v, float):
        return f"{v:.6f}"
    return str(v)


def same(cell_a, cell_b):
    """逐格比较。

    SQLite 会把 REAL 列里的整数值用 INTEGER serial type 存（省空间），
    但读取时按列 affinity 又转回 float。所以 Zig 读原始字节得到 "12"，
    Python 读逻辑列得到 "12.000000" —— 这是同一个值，不能算不一致。
    """
    if cell_a == cell_b:
        return True
    try:
        return math.isclose(float(cell_a), float(cell_b), rel_tol=0, abs_tol=1e-9)
    except ValueError:
        return False


def main(db):
    ok = True
    con = sqlite3.connect(db)
    try:
        for table in TABLES:
            proc = subprocess.run([EXE, "dump", db, table], capture_output=True)
            if proc.returncode != 0:
                print(f"[{table}] Zig 退出码 {proc.returncode}: {proc.stderr.decode('utf-8', 'replace')[:300]}")
                ok = False
                continue

            # 不经过 PowerShell 控制台，避免 UTF-8 被代码页改写
            zig_rows = [ln.split("\t") for ln in proc.stdout.decode("utf-8").splitlines()]
            py_rows = [[fmt(v) for v in row] for row in con.execute(f"SELECT * FROM {table} ORDER BY rowid")]

            if len(zig_rows) != len(py_rows):
                ok = False
                print(f"[{table}] 行数不同 ❌ Zig {len(zig_rows)} / Python {len(py_rows)}")
                continue

            bad = None
            for i, (a, b) in enumerate(zip(zig_rows, py_rows)):
                if len(a) != len(b) or not all(same(x, y) for x, y in zip(a, b)):
                    bad = (i, a, b)
                    break

            if bad is None:
                print(f"[{table}] {len(py_rows)} 行逐列一致 ✅")
            else:
                ok = False
                i, a, b = bad
                print(f"[{table}] 第 {i} 行不同 ❌")
                print(f"    Zig   : {a!r}")
                print(f"    Python: {b!r}")
    finally:
        con.close()

    print("总体：", "通过 ✅" if ok else "失败 ❌")
    return 0 if ok else 1


if __name__ == "__main__":
    if len(sys.argv) < 2:
        db = os.path.join(HERE, "profile.db")
    else:
        db = sys.argv[1]
    raise SystemExit(main(db))
