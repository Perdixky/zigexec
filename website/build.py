"""Build the bilingual site from the repository's Markdown and examples."""
import hashlib
import html
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import textwrap
from urllib.parse import unquote, urlsplit

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
OUT = HERE / "dist"
ASSET_VERSION = {
    name: hashlib.sha256((HERE / "assets" / name).read_bytes()).hexdigest()[:10]
    for name in ("site.css", "site.js", "stack.js", "chip.js", "chip.bin")
}
REPO = "https://github.com/Perdixky/zigexec"
VERSION = "v" + re.search(r'\.version = "([^"]+)"', (ROOT / "build.zig.zon").read_text())[1]
ZIG = (ROOT / ".zigversion").read_text().strip()
REVISION = os.environ.get("GITHUB_SHA", "main")
SOURCE = f"{REPO}/blob/{REVISION}/"
SITE = "https://perdixky.github.io/zigexec/"
GROUPS = [
    (("Learn", "入门"), ["README", "getting_started", "combinators", "pipelines"]),
    (("Build", "实战"), ["networking", "files", "coordination"]),
    (("Reference", "参考"), ["lifetimes", "io_uring", "reference", "migration"]),
]
PAGES = [page for _, pages in GROUPS for page in pages]
ICONS = {
    "arrow": "M4 12h16m-7-7 7 7-7 7",
    "external": "M5 19 19 5M6 5h13v13",
    "code": "m7 7-5 5 5 5m10-10 5 5-5 5M14 4l-4 16",
    "language": "M2 5h12M8 2v3m3 0c-.7 5.5-4.5 10-9 12M5 9c1 2 3 4.5 6 6m0 6 5-12h1l5 12m-9-4h7",
    "search": "M20.5 20.5 16 16M18 10.5A7.5 7.5 0 1 1 3 10.5a7.5 7.5 0 0 1 15 0Z",
    "menu": "M3 6h18M3 12h18M3 18h18",
    "close": "M5 5l14 14M5 19 19 5",
    "copy": "M8 9a1 1 0 0 1 1-1h10a1 1 0 0 1 1 1v10a1 1 0 0 1-1 1H9a1 1 0 0 1-1-1ZM4 15V5a1 1 0 0 1 1-1h10",
    "flow": "M2 6 12 1 22 6 12 11Z M2 11l10 5 10-5M2 16l10 5 10-5",
    "fork": "M4 3v9c0 3 2 4 4 4h4m7-13v4c0 3-2 4-4 4h-3m0-8v18m-4-4 4 4 4-4",
    "chip": "M5 5h14v14H5zM9 9h6v6H9zM9 2v3m6-3v3M9 19v3m6-3v3M2 9h3m-3 6h3m14-6h3m-3 6h3",
}


def icon(name):
    if name == "github":
        return """<svg viewBox="0 0 24 24" aria-hidden="true" fill="currentColor"><path d="M12 .8a11.5 11.5 0 0 0-3.6 22.4c.6.1.8-.3.8-.6v-2.2c-3.2.7-3.9-1.3-3.9-1.3-.5-1.3-1.3-1.7-1.3-1.7-1-.7.1-.7.1-.7 1.2.1 1.8 1.2 1.8 1.2 1 1.8 2.7 1.3 3.3 1 .1-.7.4-1.2.7-1.5-2.6-.3-5.3-1.3-5.3-5.7 0-1.2.5-2.3 1.2-3.1-.1-.3-.5-1.5.1-3.1 0 0 1-.3 3.2 1.2a11 11 0 0 1 5.8 0c2.2-1.5 3.2-1.2 3.2-1.2.6 1.6.2 2.8.1 3.1.7.8 1.2 1.9 1.2 3.1 0 4.4-2.7 5.4-5.3 5.7.4.4.8 1.1.8 2.2v3c0 .3.2.7.8.6A11.5 11.5 0 0 0 12 .8Z"/></svg>"""
    return f'<svg viewBox="0 0 24 24" aria-hidden="true" fill="none" stroke="currentColor" stroke-linecap="round" stroke-linejoin="round" stroke-width="1.8"><path d="{ICONS[name]}"/></svg>'


def markdown(text):
    return subprocess.run(
        ["pandoc", "-f", "gfm", "-t", "html5", "--wrap=none"],
        input=text, text=True, check=True, capture_output=True,
    ).stdout


def plain(fragment):
    return html.unescape(re.sub("<[^>]*>", "", fragment)).strip()


def write(path, content):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content)


def route(key):
    if key == "home":
        return ""
    return "docs/" + ("" if key == "README" else key.replace("_", "-") + "/")


def code_blocks(body, t):
    # Drop Pandoc's per-line links. Section anchors suffice and keep copying clean.
    body = re.sub(r'<span id="cb[^"]+"><a [^>]*></a>', '<span>', body)
    body = re.sub(r'<div class="sourceCode" id="cb\d+">', '<div class="sourceCode">', body)

    number = 0

    def block(m):
        nonlocal number
        number += 1
        lang = re.search(r'class="(?:sourceCode )?(\w+)"', m[0])
        label = lang[1] if lang else "text"
        copy = t("Copy code", "复制代码")
        return f"""<div class="snippet"><div class="codebar"><span>{label}</span>
        <button hidden type="button" data-copy aria-label="{copy}">{icon('copy')}<span>{t('Copy','复制')}</span></button></div>
        <pre tabindex="0" role="region" aria-label="{label} {t('code','代码')} {number}">{m[1]}</pre></div>"""

    return re.sub(r'<pre[^>]*>(.*?)</pre>', block, body, flags=re.S)


def homepage(t, root):
    cards = [
        ("flow", "combinators", t("Composable senders", "组合任务"),
         t("Pass a function or struct type and its captures to both <code>then</code> and <code>through</code>.",
           "用 <code>then</code> 变换任务结果，用 <code>through</code> 逐项处理数据。两者都接收函数或结构体类型及其捕获值。")),
        ("fork", "lifetimes", t("Structured concurrency", "结构化并发"),
         t("Group tasks in a scope, propagate cancellation and wait for cleanup.", "用作用域管理子任务，传递取消请求，等清理完成再退出。")),
        ("chip", "io_uring", t("Native Linux I/O", "原生 Linux I/O"),
         t("Run file and socket operations on an <code>io_uring</code> reactor with reusable buffers.", "通过 <code>io_uring</code> 驱动文件和套接字操作，复用缓冲区。")),
    ]
    features = "".join(f"""<a href="{route(key)}"><div>{icon(symbol)}{icon('external')}</div>
        <h2>{title}</h2><p>{description}</p></a>""" for symbol, key, title, description in cards)

    # Excerpts come from the same sources as the full examples.
    examples = []
    for file, start, end, name, text, target in [
        ("examples/pipeline.zig", "const work =", "    std.debug.print", t("Parallel tasks", "并行计算"),
         t("Square three numbers on a thread pool. <code>whenAll</code> passes the results to <code>Sum</code> in the original order, even if the workers finish out of order.",
           "三个线程池任务分别计算平方。即使完成顺序不同，<code>whenAll</code> 也会按照输入顺序把结果交给 <code>Sum</code>。"), "combinators"),
        (t("docs/pipelines.md", "docs/pipelines.zh-CN.md"), "const input =", t("// Success", "// 成功值"), t("Data pipeline", "数据流水线"),
         t("Read the stages from left to right. <code>take(5)</code> passes five items to <code>chunk(3)</code>. The sink counts two batches of three and two items.",
           "从左到右读这条流水线。<code>take(5)</code> 把前五项交给 <code>chunk(3)</code>，接收端数到两批，第一批三项，最后一批两项。"), "pipelines"),
        ("examples/io_uring.zig", "var buffer:", "    std.debug.print", t("File I/O", "文件 I/O"),
         t("Write to an anonymous file. The next sender uses the byte count from the write to read back exactly that many bytes.",
           "写入匿名文件。下一步根据实际写入的字节数，读回长度恰好相同的数据。"), "files"),
    ]:
        source = (ROOT / file).read_text()
        pos = source.index(start)
        excerpt = textwrap.dedent(source[source.rfind("\n", 0, pos) + 1:source.index(end, pos)]).strip()
        if target == "combinators":
            excerpt = excerpt.replace("work.syncWait(.{ .allocator = std.heap.page_allocator })",
                                      "work.syncWait(.{\n    .allocator = std.heap.page_allocator,\n})")
        code = code_blocks(markdown("```zig\n" + excerpt + "\n```"), t)
        examples.append(f"""<section class="sample"><div><h3>{name}</h3><p>{text}</p>
          <a class="more" href="{route(target)}">{t('Read the guide','阅读指南')} {icon('arrow')}</a></div>
          <div>{code}<a class="source" href="{SOURCE + file}">{file} {icon('external')}</a></div></section>""")

    return f"""<main>
    <div class="hero wrap">
      <div class="intro">
        <div class="meta"><a href="{REPO}/releases/tag/{VERSION}"><i></i>{t('Release','发布版')} {VERSION}</a><span>Zig {ZIG}</span><b>/</b>Linux</div>
        <h1 id="content" tabindex="-1">{t('Async execution<br>for <em>Zig.</em>','为 <em>Zig</em> 而生的<br>异步执行库')}</h1>
        <p>{t('Compose parallel tasks, timers, and Linux I/O with a single sender/receiver API.', '用同一套 sender/receiver 接口组合并行任务、定时器和 Linux 异步 I/O。')}</p>
        <div class="actions">
          <a class="button primary" href="{route('getting_started')}">{t('Get started','快速开始')} {icon('arrow')}</a>
          <a class="button" href="#examples">{icon('code')} {t('View examples','查看示例')}</a>
        </div>
      </div>
      <div class="stack">
        <button type="button" aria-controls="layers" aria-expanded="false" aria-describedby="chip-description" disabled>
          <canvas hidden aria-hidden="true" data-renderer="{root}assets/chip.js?v={ASSET_VERSION['chip.js']}"
                  data-mesh="{root}assets/chip.bin?v={ASSET_VERSION['chip.bin']}"></canvas>
          <span class="assembly" aria-hidden="true">
            <span class="plate lid"><img src="{root}assets/lid.webp" width="1040" height="676" alt="" draggable="false" fetchpriority="high"></span>
            <span class="plate die"><img src="{root}assets/die.webp" width="1040" height="676" alt="" draggable="false"></span>
            <span class="plate substrate"><img src="{root}assets/substrate.webp" width="1040" height="676" alt="" draggable="false"></span>
          </span>
          <span class="tilt-hint" aria-hidden="true">
            <svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round">
              <path d="M2 10h16M6 6l-4 4 4 4M14 6l4 4-4 4"/>
            </svg>
            {t("Hold and drag", "按住拖动可倾斜")}
          </span>
          <span class="stack-action">
            <span>{t("Show flow", "查看执行流程")}</span>
            <span>{t("Hide flow", "收起执行流程")}</span>
          </span>
        </button>
        <span id="chip-description" hidden>{t(
            "The three layers of the chip represent the sender, operation and receiver in zigexec, from top to bottom.",
            "芯片的三层展示了 zigexec 的执行模型，从上到下依次是 Sender、Operation 和 Receiver。"
        )}</span>
        <span class="legend" id="layers" aria-hidden="true">
          <span>Sender<small>{t('Describes work', '描述任务')}</small></span>
          <span>Operation<small>{t('Holds state', '保存执行状态')}</small></span>
          <span>Receiver<small>{t('Handles results', '处理结果')}</small></span>
        </span>
      </div>
      <script type="module" src="{root}assets/stack.js?v={ASSET_VERSION['stack.js']}"></script>
    </div>
    <div class="band"><div class="features wrap">{features}</div></div>
    <section id="examples" class="wrap examples">
      <div class="eyebrow">{t('Examples','示例')}</div><h2>{t('How the pieces fit','从代码看任务组合')}</h2>
      <div class="picker" hidden></div>
      <div class="samples">{''.join(examples)}</div>
    </section>
    <div class="band"><div class="wrap onward"><div><h2>{t('Upgrading from v0.2.0?', '从 v0.2.0 升级？')}</h2>
      <p>{t('See how to compose pipe stages and pass callbacks in the development version.', '了解开发版中如何串联流水线阶段、传入回调和捕获值。')}</p></div>
      <a class="button" href="{route('migration')}">{t('Migration guide','升级指南')} {icon('arrow')}</a>
    </div></div>
    </main>"""


def document(key, t):
    filename = key + t(".md", ".zh-CN.md")
    text = (ROOT / "docs" / filename).read_text()
    title, _, body = text.split("\n\n", 2)
    return title[2:], markdown(body)


def docs(key, t, articles, base):
    title, body = articles[key]

    def convert_link(m):
        link = m[1]
        path, marker, anchor = link.partition("#")
        if link.startswith(("http", "#")):
            return m[0]
        page = path.split(".")[0]
        if path.startswith("../"):
            target = path[3:]
            if not (ROOT / target).exists():
                raise ValueError(f"Missing repository file {path}")
            prefix = "tree" if target.endswith("/") else "blob"
            dest = f"{REPO}/{prefix}/{REVISION}/{target}"
        elif page in articles:
            dest = base + route(page)
        else:
            dest = f"{SOURCE}docs/{path}"
        return f'href="{dest}{marker}{anchor}"'

    body = re.sub('href="([^"]+)"', convert_link, body)
    body = code_blocks(body, t)
    body = body.replace("<th>", '<th scope="col">')
    body = re.sub(r"<table>(.*?)</table>", lambda m: '<div class="table-scroll" tabindex="0" role="region" aria-label="' +
                  html.escape(" · ".join(plain(cell) for cell in re.findall(r'<th[^>]*>(.*?)</th>', m[1]))) +
                  '">' + m[0] + '</div>', body, flags=re.S)
    headings = re.findall(r'<h[23] id="([^"]+)">(.*?)</h[23]>', body)
    toc = "".join(f'<a href="#{anchor}">{html.escape(plain(text))}</a>' for anchor, text in headings)
    sidebar = ""
    for group, pages in GROUPS:
        sidebar += f'<h2>{t(*group)}</h2>'
        for name in pages:
            current = ' aria-current="page"' if name == key else ""
            sidebar += f'<a href="{base + route(name)}"{current}>{articles[name][0]}</a>'

    i = PAGES.index(key)
    adjacent = ""
    for j, direction in [(i-1, t("Previous", "上一篇")), (i+1, t("Next", "下一篇"))]:
        if 0 <= j < len(PAGES):
            item = PAGES[j]
            adjacent += f'<a href="{base + route(item)}"><small>{direction}</small>{articles[item][0]}</a>'

    label = t("Search docs", "搜索文档")
    return f"""<main class="reader wrap">
      <div class="sidebar">
        <button type="button" class="find" hidden>{icon('search')}{label}<kbd>⌘ K</kbd></button>
        <button type="button" class="disclose" hidden aria-expanded="false" aria-controls="chapters">{icon('menu')}{t('Chapters','目录')}</button>
        <div class="chapter-panel"><nav id="chapters" aria-label="{t('Chapters','文档目录')}">{sidebar}</nav></div>
      </div>
      <article>
        <div class="eyebrow">zigexec · {t('Development','开发版')}</div>
        <h1 id="content" tabindex="-1">{title}</h1>
        {body}
        <nav class="pager" aria-label="{t('Related chapters','相邻章节')}">{adjacent}</nav>
      </article>
      <aside><nav class="toc" aria-label="{t('On this page','本页目录')}"><h2>{t('On this page','本页目录')}</h2>{toc}</nav>
      <a class="source" href="{SOURCE}docs/{key}{t('.md','.zh-CN.md')}">{t('View Markdown','查看 Markdown')} {icon('external')}</a></aside>
    </main>
    <dialog closedby="any" aria-label="{label}"><search><label for="term">{icon("search")}{label}</label>
      <input id="term" type="search" autocomplete="off" autofocus>
      <form method="dialog"><button aria-label="{t('Close','关闭')}">{icon("close")}</button></form>
    </search><p role="status"></p><div id="matches"></div></dialog>"""


def render(key, t, articles):
    root = "../" * (t("", "zh/") + route(key)).count("/") or "./"
    base = "../" * route(key).count("/") or "./"
    home = key == "home"
    desc = t("Composable async execution and Linux I/O for Zig.", "面向 Zig 的可组合异步执行与 Linux I/O 库。")
    title = "zigexec — " + desc if home else articles[key][0] + " · zigexec"
    switch = root + t("zh/", "") + route(key)
    nav = ""
    for page, label in [("home",t("Overview","概览")), ("README", t("Docs","文档")), ("examples",t("Examples","示例")), ("reference",t("API Reference","API 索引"))]:
        link = base + ("#examples" if page == "examples" else route(page))
        current = ' aria-current="page"' if page == key else ""
        if page == "README" and key not in ("home", "README", "reference"):
            current = ' aria-current="location"'
        nav += f'<a href="{link}"{current}>{label}</a>'
    brand = f'<a class="brand" href="{base}"><img src="{root}assets/mark.svg" width="34" height="31" alt="">zigexec</a>'
    return f"""<!doctype html>
<html lang="{t('en','zh-CN')}">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>{title}</title>
  <meta name="description" content="{desc if home else title + ' · ' + desc}">
  <link rel="alternate" hreflang="en" href="{SITE}{route(key)}">
  <link rel="alternate" hreflang="zh-CN" href="{SITE}zh/{route(key)}">
  <link rel="icon" href="{root}assets/mark.svg">
  <link rel="preload" as="font" href="{root}assets/geist.woff2" type="font/woff2" crossorigin>
  <link rel="stylesheet" href="{root}assets/site.css?v={ASSET_VERSION['site.css']}">
  <script type="module" src="{root}assets/site.js?v={ASSET_VERSION['site.js']}"></script>
</head>
<body data-base="{base}">
<header><a class="skip" href="#content">{t('Skip to content','跳至正文')}</a>
  <div class="wrap bar">{brand}
    <nav aria-label="{t('Main','主导航')}">{nav}</nav>
    <div class="tools">
      <a href="{switch}" lang="{t('zh-CN','en')}">{icon('language')}{t('中文','EN')}</a>
      <a class="github" href="{REPO}" aria-label="GitHub">{icon('github')}<span>GitHub</span>{icon('external')}</a>
    </div>
  </div>
</header>
{homepage(t, root) if home else docs(key, t, articles, base)}
<footer><div class="wrap">{brand}<a href="{SOURCE}LICENSE">MPL 2.0</a>
<a href="{REPO}/tree/{REVISION}/benchmarks">{t('Benchmarks','性能基准')} {icon('external')}</a>
<a href="{REPO}/releases">{t('Releases','版本记录')} {icon('external')}</a></div></footer>
<div id="notice" role="status"></div>
</body></html>"""


def search_index(articles):
    index = []
    for page, (title, body) in articles.items():
        for section in re.split(r"(?=<h[23] )", body):
            heading = re.match(r'<h[23] id="([^"]+)">(.*?)</h[23]>', section)
            if not section.strip():
                continue
            anchor, text = heading.groups() if heading else ("", "")
            index.append(dict(page=title, heading=plain(text), url=route(page) + ("#" + anchor if anchor else ""),
                              text=" ".join(plain(section).split())))
    return json.dumps(index, ensure_ascii=False)


def check_links():
    pages = {p: p.read_text() for p in OUT.rglob("*.html")}
    for page, body in pages.items():
        for url in re.findall(r'(?:href|src)="([^"]+)"', body):
            parts = urlsplit(url)
            if parts.scheme:
                continue
            file = (page.parent / parts.path).resolve() if parts.path else page
            if file.is_dir():
                file /= "index.html"
            if not file.is_file() or (parts.fragment and f'id="{unquote(parts.fragment)}"' not in pages[file]):
                raise ValueError(f"{page} links to missing {url}")
    print(f"Verified links and anchors in {len(pages)} pages.")


if __name__ == "__main__":
    shutil.copytree(HERE / "assets", OUT / "assets", dirs_exist_ok=True)
    for language, prefix in enumerate(["", "zh/"]):
        def translate(en, zh):
            return (en, zh)[language]

        articles = {key: document(key, translate) for key in PAGES}
        write(OUT / prefix / "search.json", search_index(articles))
        for key in ["home", *PAGES]:
            path = prefix + route(key)
            write(OUT / path / "index.html", render(key, translate, articles))
    check_links()
