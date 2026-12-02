# -*- coding: utf-8 -*-
"""
把 add_comments.py 里的注释字典同步回建表脚本（anjuhe_schema.sql /
device_threshold_table.sql），保证以后重建库也带备注。

只做一件事：给字段行尾部补 ` COMMENT '...'`，不动类型、不动对齐、不动已有的。
注意：建表脚本里的字段名没有反引号，用空格对齐，所以正则是「标识符 + 空白 + 定义」。
"""
import os
import re
import sys

BASE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, BASE)
from add_comments import COMMENTS  # noqa: E402

FILES = ["anjuhe_schema.sql", "device_threshold_table.sql",
         "sensor_table.sql", "data_request_table.sql"]

TABLE_RE = re.compile(r"^CREATE TABLE (?:IF NOT EXISTS )?(\w+)")
COL_RE = re.compile(r"^(\s*)`?([A-Za-z_]\w*)`?\s+(\S.*)$")
# 这些关键字打头的行不是字段定义
NON_COL = {"PRIMARY", "UNIQUE", "KEY", "CONSTRAINT", "INDEX", "FOREIGN", "CHECK", "PARTITION"}


def process(path):
    with open(path, encoding="utf-8", newline="") as f:
        lines = f.readlines()

    table = None
    out, added = [], []
    for raw in lines:
        eol = raw[len(raw.rstrip("\r\n")):] or "\n"
        line = raw.rstrip("\r\n")
        m_table = TABLE_RE.match(line)
        if m_table:
            table = m_table.group(1)

        m = COL_RE.match(line)
        if table and m:
            _indent, col, defn = m.groups()
            key = "%s.%s" % (table, col)
            if (col.upper() not in NON_COL and key in COMMENTS
                    and "COMMENT" not in defn.upper()):
                body = line.rstrip()
                comma = ""
                if body.endswith(","):
                    body, comma = body[:-1].rstrip(), ","
                line = "%s COMMENT '%s'%s" % (
                    body, COMMENTS[key].replace("'", "''"), comma)
                added.append(key)
        out.append(line + eol)

    with open(path, "w", encoding="utf-8", newline="") as f:
        f.writelines(out)
    print("%s: 补 %d 条" % (os.path.basename(path), len(added)))
    for k in added[:3]:
        print("   例：" + k)


if __name__ == "__main__":
    for fn in FILES:
        p = os.path.join(BASE, fn)
        if os.path.exists(p):
            process(p)
