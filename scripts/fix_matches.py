# -*- coding: utf-8 -*-
"""把 Swift 6 专有的 String.matches(of:) 换成 NSRegularExpression 写法。

原因：matches(of:) 在 iOS 17 部署目标下可能报 "only available in iOS 18.0 or newer"。
"""

import io

P = 'Tests/HaiJiaoCoreTests/UrlSanitizerTests.swift'

with io.open(P, encoding='utf-8') as f:
    d = f.read()

orig = d

# 1) 替换两处调用
d = d.replace(
    'let triples = fixed.matches(of: "%[0-9A-F]{2}")',
    'let triples = regexMatches("%[0-9A-F]{2}", in: fixed)',
)
d = d.replace(
    'for t in fixed.matches(of: "%[0-9A-Fa-f]{2}") {',
    'for t in regexMatches("%[0-9A-Fa-f]{2}", in: fixed) {',
)

# 2) 加 helper（插到最后一个右花括号之前）
helper = '''
    // MARK: - 辅助

    /// 用 NSRegularExpression 提取正则匹配的子串。
    /// 替代 `String.matches(of:)`（Swift 6 stdlib API，iOS 17 部署目标下不可用）。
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

if 'regexMatches' not in d:
    idx = d.rstrip().rfind('}')
    if idx < 0:
        raise SystemExit('no closing brace found')
    d = d.rstrip()[:idx].rstrip() + '\n' + helper + '}\n'

with io.open(P, 'w', encoding='utf-8') as f:
    f.write(d)

print('changed:', d != orig)
print('remaining matches(of:):', d.count('matches(of:'))
print('regexMatches count:', d.count('regexMatches'))
