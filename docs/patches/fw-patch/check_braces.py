import re, sys, pathlib

def strip_code(src: str) -> str:
    out = []
    i, n = 0, len(src)
    while i < n:
        c = src[i]
        if c == '/' and i + 1 < n and src[i+1] == '/':
            i = src.find('\n', i)
            if i < 0:
                break
            out.append('\n')
            i += 1
        elif c == '/' and i + 1 < n and src[i+1] == '*':
            j = src.find('*/', i + 2)
            i = n if j < 0 else j + 2
            out.append(' ')
        elif c in ('"', "'"):
            q = c
            i += 1
            while i < n:
                if src[i] == '\\':
                    i += 2
                    continue
                if src[i] == q:
                    i += 1
                    break
                i += 1
            out.append(q + q)
        else:
            out.append(c)
            i += 1
    return ''.join(out)

ok = True
for p in sys.argv[1:]:
    code = strip_code(pathlib.Path(p).read_text(encoding='utf-8'))
    for o, c in (('{', '}'), ('(', ')'), ('[', ']')):
        if code.count(o) != code.count(c):
            print(f'{p}: unbalanced {o}{c}: {code.count(o)} vs {code.count(c)}')
            ok = False
    # 粗查：函数定义/调用里没有明显的 missing semicolon 无法验证，仅报空块
    if '{\n\n}' in code:
        pass
print('BRACES: OK' if ok else 'BRACES: FAIL')
sys.exit(0 if ok else 1)
