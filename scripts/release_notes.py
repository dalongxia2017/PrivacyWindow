#!/usr/bin/env python3
"""生成 GitHub Release 的正文（更新内容 + 安装说明 + SHA-256）。

用法：
    python3 scripts/release_notes.py \
        --version 0.1.0 --tag v0.1.0 --repo dalongxia2017/PrivacyWindow \
        --asset build/release/PrivacyWindow-0.1.0.dmg \
        --asset build/release/PrivacyWindow-0.1.0.zip \
        --output build/release/notes.md

正文来源按优先级：
1. CHANGELOG.md 里版本对应的小节（`## 0.1.0`、`## v0.1.0`、`## [0.1.0]` 都认）。
2. 没有对应小节时，用 `git log <上一个 tag>..<tag>` 的提交标题兜底（同时打一条 warning）。
"""

import argparse
import hashlib
import re
import subprocess
import sys
from pathlib import Path

VERSION_RE = re.compile(r"^v?(\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.-]+)?)$")


def run(cmd):
    return subprocess.run(cmd, check=True, text=True, capture_output=True).stdout


def extract_changelog(path, version):
    """返回 CHANGELOG.md 里对应版本的小节正文；没有返回 None。"""
    path = Path(path)
    if not path.is_file():
        return None

    body = []
    inside = False
    for line in path.read_text(encoding="utf-8").splitlines():
        if line.startswith("## "):
            if inside:
                break
            heading = line[3:].strip()
            token = heading.split()[0] if heading else ""
            match = VERSION_RE.match(token.strip("[]"))
            if match and match.group(1) == version:
                inside = True
            continue
        if inside:
            body.append(line)

    text = "\n".join(body).strip()
    return text or None


def previous_tag(tag):
    try:
        return run(["git", "describe", "--tags", "--abbrev=0", tag + "^"]).strip()
    except subprocess.CalledProcessError:
        return None


def commit_notes(tag):
    prev = previous_tag(tag)
    rev_range = prev + ".." + tag if prev else tag
    try:
        log = run(["git", "log", "--no-merges", "--pretty=format:- %s", rev_range])
    except subprocess.CalledProcessError:
        # tag 不存在（本地试跑时常见）或仓库太浅，交给调用方报错。
        return None, prev
    lines = [line for line in log.splitlines() if line.strip()]
    if not lines:
        return None, prev
    return "\n".join(lines), prev


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def compose(notes, version, tag, repo, prev, assets):
    lines = ["## 更新内容", "", notes.strip(), "", "---", "", "## 安装", ""]
    dmg = next((asset for asset in assets if asset.suffix == ".dmg"), None)
    if dmg is not None:
        lines += [
            "1. 下载下面的 `%s`。" % dmg.name,
            "2. 打开 dmg，把「隐私窗口」拖进「应用程序」文件夹。",
        ]
    else:
        lines += [
            "1. 下载下面的压缩包，解压后把「隐私窗口」拖进「应用程序」文件夹。",
        ]
    lines += [
        "",
        "**首次打开可能被 Gatekeeper 拦下**：本版本是 ad-hoc 签名、未公证。"
        "右键 App →「打开」即可；如果提示“已损坏”，执行",
        "",
        "   ```bash",
        "   xattr -dr com.apple.quarantine /Applications/PrivacyWindow.app",
        "   ```",
        "",
        "**系统要求**：macOS 14.0 或更高，Apple 芯片（arm64）。",
        "",
    ]

    if assets:
        lines += ["## 文件校验（SHA-256）", "", "```text"]
        for asset in assets:
            lines.append("%s  %s" % (sha256(asset), asset.name))
        lines += ["```", ""]

    if prev:
        lines += [
            "**完整变更**：[`%s...%s`](https://github.com/%s/compare/%s...%s)"
            % (prev, tag, repo, prev, tag),
            "",
        ]
    lines += [
        "**更新记录**：[CHANGELOG.md](https://github.com/%s/blob/%s/CHANGELOG.md)"
        % (repo, tag),
    ]
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--version", required=True, help="不带 v 的版本号，如 0.1.0")
    parser.add_argument("--tag", required=True, help="git tag，如 v0.1.0")
    parser.add_argument("--repo", default="dalongxia2017/PrivacyWindow", help="owner/repo")
    parser.add_argument("--changelog", default="CHANGELOG.md", help="CHANGELOG 路径")
    parser.add_argument(
        "--asset", action="append", default=[], help="要写进校验和的发布文件，可重复"
    )
    parser.add_argument("--output", required=True, help="输出文件")
    args = parser.parse_args()

    assets = [Path(path) for path in args.asset]
    for asset in assets:
        if not asset.is_file():
            sys.exit("找不到发布文件：%s" % asset)

    notes = extract_changelog(args.changelog, args.version)
    prev = previous_tag(args.tag)
    if notes is None:
        notes, prev = commit_notes(args.tag)
        print(
            "::warning::%s 里没有 %s 小节，正文改用 git log 生成。"
            % (args.changelog, args.version)
        )
    if notes is None:
        sys.exit("无法生成更新内容：%s 没有对应小节，git log 也是空的。" % args.changelog)

    body = compose(notes, args.version, args.tag, args.repo, prev, assets)
    output = Path(args.output)
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(body, encoding="utf-8")
    print("已生成 %s（%d 字节）" % (output, len(body.encode("utf-8"))))


if __name__ == "__main__":
    main()
