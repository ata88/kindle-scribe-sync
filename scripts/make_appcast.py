#!/usr/bin/env python3
"""Write a Sparkle appcast.xml for one release.

usage: make_appcast.py VERSION BUILD ZIP_URL LENGTH ED_SIGNATURE NOTES_MD OUT
"""
import html
import re
import sys
from email.utils import formatdate


def inline(text: str) -> str:
    """Bold, code and links of one line; everything else is escaped.

    >>> inline("**Neu:** `a < b` und [mehr](https://example.com/?a=1&b=2)")
    '<b>Neu:</b> <code>a &lt; b</code> und <a href="https://example.com/?a=1&amp;b=2">mehr</a>'
    >>> inline("2 * 3 * 4 und **offen")
    '2 * 3 * 4 und **offen'
    """
    out = []
    for part in re.split(r"(`[^`]+`)", text):   # nothing inside code is formatted
        if len(part) > 2 and part[0] == part[-1] == "`":
            out.append(f"<code>{html.escape(part[1:-1])}</code>")
            continue
        t = html.escape(part)
        t = re.sub(r"\[([^\]]+)\]\((https?://[^)\s]+)\)", r'<a href="\2">\1</a>', t)
        out.append(re.sub(r"\*\*(\S(?:.*?\S)?)\*\*", r"<b>\1</b>", t))
    return "".join(out)


def md_to_html(md: str) -> str:
    """
    >>> print(md_to_html("# Titel\\n\\n**Kurz.**\\n\\n- **A:** b\\n- c"))
    <h3>Titel</h3>
    <p><b>Kurz.</b></p>
    <ul>
    <li><b>A:</b> b</li>
    <li>c</li>
    </ul>
    """
    out, in_list = [], False
    for line in md.splitlines():
        t = line.strip()
        if re.match(r"^[-*] ", t):
            if not in_list:
                out.append("<ul>"); in_list = True
            out.append(f"<li>{inline(t[2:])}</li>")
            continue
        if in_list:
            out.append("</ul>"); in_list = False
        if t.startswith("#"):
            out.append(f"<h3>{inline(t.lstrip('#').strip())}</h3>")
        elif t:
            out.append(f"<p>{inline(t)}</p>")
    if in_list:
        out.append("</ul>")
    return "\n".join(out)


def main() -> None:
    version, build, url, length, sig, notes_path, out = sys.argv[1:8]
    notes = open(notes_path, encoding="utf-8").read() if notes_path != "-" else ""
    xml = f"""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Scribe Sync</title>
    <link>https://github.com/ata88/kindle-scribe-sync</link>
    <item>
      <title>Version {html.escape(version)}</title>
      <pubDate>{formatdate(usegmt=True)}</pubDate>
      <sparkle:version>{html.escape(build)}</sparkle:version>
      <sparkle:shortVersionString>{html.escape(version)}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
      <description><![CDATA[{md_to_html(notes)}]]></description>
      <enclosure url="{html.escape(url)}" length="{int(length)}" type="application/octet-stream" sparkle:edSignature="{html.escape(sig)}"/>
    </item>
  </channel>
</rss>
"""
    open(out, "w", encoding="utf-8").write(xml)


if __name__ == "__main__":
    main()
