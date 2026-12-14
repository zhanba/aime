#!/usr/bin/env python3
"""往 cjk_tokens.json 增量补 ASCII 词元（上下文保留英文用，2026-08-03）。

背景：encodeContext 只认词元表，表里没有 ASCII 词元时英文/数字前文被整段丢掉。
线上 43% 带上下文的解码含英文混排（用户是程序员），丢英文让模型在错误的上下文
上条件解码（「看下 claude code 的」→「看下…的」→ shixian 解成「是见」）。

策略：不重导 CJK 部分（口径保持原样），只从 tokenizer.json 增补：
  - 可打印 ASCII（0x20-0x7E）组成、id < ID_CUTOFF 的词元（BPE id 序≈频率序，
    低 id 覆盖常用英文子词已足够——上下文只做前缀先验，不需要逐词元 canonical）；
  - 全部 95 个单字符可打印 ASCII 词元（无视 id，兜底保证任何字符都不被丢）。
ASCII 词元只会被 encodeContext 用到：解码约束集从拼音格子的 CJK 字出发查表，
永远不会摸到它们。

用法：python3 scripts/export_ascii_tokens.py <tokenizer.json> <cjk_tokens.json...>
对每个目标文件原地改写；重复运行幂等。
"""

import json
import re
import sys

ID_CUTOFF = 50000
ASCII_RE = re.compile(r"^[\x20-\x7E]+$")
# 上下文标点与换行（用于保留半句续打的句界信息，如「被封了，」「可看\n」「可以；」）。
# 解码约束只从拼音格子的 CJK 单字查表，这些词元永远不会进入输出候选。
CONTEXT_PUNCT_CHARS = set("\n\r\t，。？！；：、（）《》“”‘’—…·【】「」『』～")
CONTEXT_PUNCT_RE = re.compile(r"^[\n\r\t，。？！；：、（）《》“”‘’—…·【】「」『』～]+$")


def bytes_to_unicode():
    """GPT-2 系 byte-level BPE 的字节↔unicode 映射（Qwen 同款）。"""
    bs = list(range(ord("!"), ord("~") + 1)) + list(range(0xA1, 0xAD)) + list(range(0xAE, 0x100))
    cs = bs[:]
    n = 0
    for b in range(256):
        if b not in bs:
            bs.append(b)
            cs.append(256 + n)
            n += 1
    return {chr(c): b for c, b in zip(cs, bs)}


def extra_context_tokens(tokenizer_path):
    vocab = json.load(open(tokenizer_path))["model"]["vocab"]
    u2b = bytes_to_unicode()
    out = {}
    for surface, token_id in vocab.items():
        try:
            raw = bytes(u2b[ch] for ch in surface).decode("utf-8")
        except (KeyError, UnicodeDecodeError):
            continue
        if ASCII_RE.match(raw):
            if token_id < ID_CUTOFF or len(raw) == 1:
                out[str(token_id)] = raw
        elif CONTEXT_PUNCT_RE.match(raw):
            if len(raw) == 1 or token_id < ID_CUTOFF:
                out[str(token_id)] = raw
    return out


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    tokenizer_path, targets = sys.argv[1], sys.argv[2:]
    additions = extra_context_tokens(tokenizer_path)
    print(f"上下文补充词元 {len(additions)} 条（ASCII + 中文标点/换行）")
    for target in targets:
        table = json.load(open(target))
        before = len(table["tokens"])
        # 先清掉旧的 ASCII / 标点词元再并入，改配置重跑时不留残留
        table["tokens"] = {
            i: s for i, s in table["tokens"].items()
            if not ASCII_RE.match(s) and not CONTEXT_PUNCT_RE.match(s)
        }
        cjk = len(table["tokens"])
        table["tokens"].update(additions)
        json.dump(table, open(target, "w"), ensure_ascii=False, separators=(",", ":"))
        print(f"{target}: CJK {cjk} + 补充 {len(additions)} = {len(table['tokens'])}（原 {before}）")


if __name__ == "__main__":
    main()
