#!/usr/bin/env python3
"""
Compiles OSS Mozc dictionary files (id.def, dictionary00..09.txt, single_kanji.tsv)
into Wakamurasaki's zero-parse mmap-ready binary dictionary (`system_dictionary.bin`).

Mozc dictionary data is licensed under BSD-3-Clause (Copyright Google Inc.).
"""

import argparse
import glob
import os
import struct
import urllib.request

MOZC_BASE_URL = "https://raw.githubusercontent.com/google/mozc/master/src/data"

FLAG_COMMON_WORD = 0x01
FLAG_PROPER_NOUN = 0x02
FLAG_SINGLE_KANJI = 0x04
FLAG_STEM_OR_AFFIX = 0x08


def hira_to_kata(text: str) -> str:
    out = []
    for ch in text:
        cp = ord(ch)
        if 0x3041 <= cp <= 0x3096:
            out.append(chr(cp + 0x60))
        else:
            out.append(ch)
    return "".join(out)


def is_pure_kana(surface: str, yomi_hira: str, yomi_kata: str) -> bool:
    return surface == yomi_hira or surface == yomi_kata


def classify_pos(pos_str: str):
    """
    Returns (keep: bool, cost_penalty: int, flags: int) based on MeCab/Mozc POS string.
    Filters out incomplete conjugated verb/adjective stems (e.g. 未然形 '派し', 未然ウ接続 '削ご')
    and zero-cost suffix noise (e.g. 接尾 '死' cost 0) from hijacking standalone lookups.
    """
    parts = pos_str.split(",")
    major = parts[0] if len(parts) > 0 else ""
    sub1 = parts[1] if len(parts) > 1 else ""
    conj_form = parts[5] if len(parts) > 5 else ""

    if major in ("BOS/EOS", "助詞", "助動詞", "フィラー", "その他"):
        return (False, 0, 0)

    if major == "記号":
        if sub1 in ("句点", "読点", "括弧開", "括弧閉"):
            return (False, 0, 0)
        return (True, 1800, FLAG_COMMON_WORD)

    if major == "名詞":
        if sub1 in ("一般", "サ変接続", "形容動詞語幹", "副詞可能", "ナイ形容詞語幹", "代名詞", "数", "接続詞的"):
            return (True, 0, FLAG_COMMON_WORD)
        if sub1 == "固有名詞":
            return (True, 650, FLAG_PROPER_NOUN)
        if sub1 in ("接尾", "非自立", "動詞非自立的", "特殊", "引用文字列", "接尾可能"):
            return (True, 5200, FLAG_STEM_OR_AFFIX)
        return (True, 800, FLAG_COMMON_WORD)

    if major in ("副詞", "連体詞", "接続詞", "感動詞"):
        return (True, 150, FLAG_COMMON_WORD)

    if major == "接頭詞":
        return (True, 3500, FLAG_STEM_OR_AFFIX)

    if major in ("動詞", "形容詞"):
        if sub1 != "自立":
            return (False, 0, 0)
        if conj_form == "基本形":
            return (True, 100, FLAG_COMMON_WORD)
        if conj_form == "連用形":
            # Noun-like verb stems (e.g. 話し, 志し, 考え方 root) kept with penalty below true nouns (話, 志)
            return (True, 1800, FLAG_STEM_OR_AFFIX)
        return (False, 0, 0)

    return (False, 0, 0)


def ensure_mozc_sources(src_dir: str):
    os.makedirs(src_dir, exist_ok=True)
    needed = [("id.def", f"{MOZC_BASE_URL}/dictionary_oss/id.def"),
              ("single_kanji.tsv", f"{MOZC_BASE_URL}/single_kanji/single_kanji.tsv")]
    for i in range(10):
        needed.append((f"dictionary0{i}.txt", f"{MOZC_BASE_URL}/dictionary_oss/dictionary0{i}.txt"))

    for fname, url in needed:
        fpath = os.path.join(src_dir, fname)
        if not os.path.exists(fpath) or os.path.getsize(fpath) < 100:
            print(f"[若紫] Downloading Mozc {fname}...")
            urllib.request.urlretrieve(url, fpath)


def build_binary_dictionary(src_dir: str, out_path: str, max_per_reading: int = 24):
    pos_info = {}
    with open(os.path.join(src_dir, "id.def"), encoding="utf-8") as f:
        for line in f:
            parts = line.strip().split(" ", 1)
            if len(parts) == 2:
                pos_info[int(parts[0])] = classify_pos(parts[1])

    # reading_kata -> { surface -> (best_cost, flags) }
    by_reading: dict[str, dict[str, tuple[int, int]]] = {}

    dict_files = sorted(glob.glob(os.path.join(src_dir, "dictionary0*.txt")))
    for path in dict_files:
        with open(path, encoding="utf-8") as f:
            for line in f:
                cols = line.rstrip("\n").split("\t")
                if len(cols) < 5:
                    continue
                yomi_hira, lid_s, _, cost_s, surface = cols[0], cols[1], cols[2], cols[3], cols[4]
                if not yomi_hira or not surface:
                    continue
                keep, penalty, flags = pos_info.get(int(lid_s), (False, 0, 0))
                if not keep:
                    continue

                yomi_kata = hira_to_kata(yomi_hira)
                # ConversionSession already adds pure Hiragana & Katakana fallbacks
                if is_pure_kana(surface, yomi_hira, yomi_kata):
                    continue

                if len(yomi_kata.encode("utf-8")) > 65000 or len(surface.encode("utf-8")) > 250:
                    continue

                adj_cost = max(1, min(65000, int(cost_s) + penalty))
                bucket = by_reading.get(yomi_kata)
                if bucket is None:
                    bucket = {}
                    by_reading[yomi_kata] = bucket

                prev = bucket.get(surface)
                if prev is None or adj_cost < prev[0]:
                    merged_flags = flags | (prev[1] if prev else 0)
                    bucket[surface] = (adj_cost, merged_flags)

    # Merge curated top single-kanji entries
    sk_path = os.path.join(src_dir, "single_kanji.tsv")
    if os.path.exists(sk_path):
        with open(sk_path, encoding="utf-8") as f:
            for line in f:
                cols = line.rstrip("\n").split("\t")
                if len(cols) < 2:
                    continue
                yomi_hira, kanjis = cols[0], cols[1]
                if not yomi_hira or not kanjis:
                    continue
                yomi_kata = hira_to_kata(yomi_hira)
                bucket = by_reading.setdefault(yomi_kata, {})
                for rank, ch in enumerate(kanjis[:16]):
                    ch_bytes = ch.encode("utf-8")
                    if len(ch_bytes) > 250:
                        continue
                    sk_cost = min(65000, 6200 + rank * 90)
                    prev = bucket.get(ch)
                    if prev is None:
                        bucket[ch] = (sk_cost, FLAG_SINGLE_KANJI)
                    else:
                        bucket[ch] = (min(prev[0], sk_cost), prev[1] | FLAG_SINGLE_KANJI)

    # Sort readings strictly by UTF-8 byte sequence for O(log N) raw-byte binary search in Swift
    sorted_readings = sorted(by_reading.keys(), key=lambda s: s.encode("utf-8"))

    string_offsets: dict[bytes, int] = {}
    string_chunks: list[bytes] = []
    pool_size = 0

    def intern_bytes(b: bytes) -> int:
        nonlocal pool_size
        off = string_offsets.get(b)
        if off is not None:
            return off
        off = pool_size
        string_offsets[b] = off
        string_chunks.append(b)
        pool_size += len(b)
        return off

    readings_records = bytearray()
    entries_records = bytearray()
    total_entries = 0

    for r_str in sorted_readings:
        bucket = by_reading[r_str]
        if not bucket:
            continue
        ranked = sorted(bucket.items(), key=lambda kv: (kv[1][0], kv[0]))[:max_per_reading]
        r_bytes = r_str.encode("utf-8")
        r_off = intern_bytes(r_bytes)
        first_idx = total_entries
        count = len(ranked)

        # ReadingRecord: <I H H I (readingOffset, readingLen, entryCount, firstEntryIndex) = 12 bytes
        readings_records.extend(struct.pack("<IHHI", r_off, len(r_bytes), count, first_idx))

        for surf_str, (cost, flags) in ranked:
            s_bytes = surf_str.encode("utf-8")
            s_off = intern_bytes(s_bytes)
            # EntryRecord: <I B B H (surfaceOffset, surfaceLen, flags, cost) = 8 bytes
            entries_records.extend(struct.pack("<IBBH", s_off, len(s_bytes), flags, cost))
            total_entries += 1

    reading_count = len(readings_records) // 12
    header_size = 32
    readings_offset = header_size
    entries_offset = readings_offset + len(readings_records)
    # Pad to 4-byte boundary before string pool (readings is *12, entries is *8, already 4-byte aligned)
    pool_offset = entries_offset + len(entries_records)

    header = struct.pack(
        "<4sIIIIIII",
        b"WKSD",
        1,
        reading_count,
        total_entries,
        readings_offset,
        entries_offset,
        pool_offset,
        pool_size,
    )

    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
    with open(out_path, "wb") as out:
        out.write(header)
        out.write(readings_records)
        out.write(entries_records)
        for chunk in string_chunks:
            out.write(chunk)

    size_mb = os.path.getsize(out_path) / (1024 * 1024)
    print(f"[若紫] Built {out_path}: {reading_count:,} readings, {total_entries:,} entries ({size_mb:.2f} MB)")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--mozc-dir", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument("--max-per-reading", type=int, default=20)
    args = parser.parse_args()

    ensure_mozc_sources(args.mozc_dir)
    build_binary_dictionary(args.mozc_dir, args.output, max_per_reading=args.max_per_reading)


if __name__ == "__main__":
    main()
