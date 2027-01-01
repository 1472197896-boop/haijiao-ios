# -*- coding: utf-8 -*-
"""按行重写被字符丢失破坏的测试代码。"""

import io
import re

P = 'Tests/HaiJiaoCoreTests/UrlSanitizerTests.swift'

with io.open(P, encoding='utf-8') as f:
    lines = f.read().split('\n')

out = []
for ln in lines:
    # 修复被吞字符的那一行
    if 'regexMatches' in ln and 'for t in' in ln:
        ln = '        for t in regexMatches("%[0-9A-Fa-f]{2}", in: fixed) {'
    # 修复 triples 那行（如果也被吞过）
    if 'let triples =' in ln and 'regexMatches' in ln:
        ln = '        let triples = regexMatches("%[0-9A-F]{2}", in: fixed)'
    out.append(ln)

d = '\n'.join(out)

# 如果 helper 缺失或损坏，补一个干净的
if 'private func regexMatches' not in d:
    helper = '''
    // MARK: - 辅助

    /// 用 NSRegularExpression 提取正则匹配的子串。
    /// 替代 String.matches(of:)（Swift 6 stdlib API，iOS 17 部署目标下不可用）。
    private func regexMatches(_ pattern: String, in text: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        return re.matches(in: text, options: [], range: range).compactMap { m in
            guard m.numberOfRanges > 0 else { return nil }
            return ns.substring(with: m.range(at: 0))
        }
    }
'''
    idx = d.rstrip().rfind('}')
    d = d.rstrip()[:idx].rstrip() + '\n' + helper + '}\n'

# 自检
bad = []
for i, ln in enumerate(d.split('\n'), 1):
    if 'regexMatches' in ln and 'private func' not in ln:
        # 调用行必须形如 regexMatches("...", in: ...)
        if not re.search(r'regexMatches\("[^"]*",\s*in:\s*\w+\)', ln):
            bad.append('line %d: %s' % (i, ln.strip()))
if bad:
    raise SystemExit('SELF-CHECK FAILED:\n' + '\n'.join(bad))

with io.open(P, 'w', encoding='utf-8') as f:
    f.write(d)

print('ok, lines:', len(d.split('\n')))
