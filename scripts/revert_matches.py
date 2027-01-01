# -*- coding: utf-8 -*-
"""回退 matches(of:) 的修改。

原因：这个测试文件里本来就有一个 `extension String { func matches(of:) }`（自己实现的），
所以 `matches(of:)` 完全可用，是我误判了 Swift 6 API。回退到干净状态。
"""

import io
import re

P = 'Tests/HaiJiaoCoreTests/UrlSanitizerTests.swift'

with io.open(P, encoding='utf-8') as f:
    d = f.read()

# 1) 删掉我误加的、位于 class 外的 helper 块
d = re.sub(
    r"\n\n    // MARK: - 辅助\n\n    用 NSRegularExpression.*?\n    func regexMatches.*?\n    \}\n\}\n",
    "\n",
    d,
    flags=re.S,
)
# 上面可能因字符丢失没匹配上，用行级清理兜底
lines = d.split('\n')
out = []
skip = False
for ln in lines:
    if '// MARK: - 辅助' in ln and ln.startswith('    //'):
        skip = True
    if skip:
        # 直到遇到 class 结束的大括号就停
        if ln.strip() == '}' and ln.startswith('}'):
            skip = False
            continue
        continue
    out.append(ln)
d = '\n'.join(out)

# 2) 恢复两处调用为 matches(of:)
d = d.replace(
    'let triples = regexMatches("%[0-9A-F]{2}", in: fixed)',
    'let triples = fixed.matches(of: "%[0-9A-F]{2}")',
)
d = d.replace(
    'for t in regexMatches("%[0-9A-Fa-f]{2}", in: fixed) {',
    'for t in fixed.matches(of: "%[0-9A-Fa-f]{2}") {',
)

# 3) 去掉文件末尾多余的 }
d = d.rstrip()
if d.endswith('}\n}') or d.endswith('}}'):
    d = d.rstrip()
    while d.endswith('}\n}'):
        d = d[:-3].rstrip()
    d += '\n}\n'
# 统一：文件应以恰好一个 class 结束
if not d.rstrip().endswith('}'):
    d = d.rstrip() + '\n}\n'

with io.open(P, 'w', encoding='utf-8') as f:
    f.write(d)

# 自检
print('remaining regexMatches:', d.count('regexMatches'))
print('matches(of:) calls:', d.count('matches(of:'))
print('braces at line-start:', len([l for l in d.split('\n') if l.startswith('}')]))
print('lines:', len(d.split('\n')))
