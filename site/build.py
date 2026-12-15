# Builds handy.yashanand.dev into site/dist: the landing page, docs/*.md as /docs/<name>,
# privacy at /privacy, the agentd installer at /install, and /app (the App Store, when listed).
#   pip install markdown==3.7 && python3 site/build.py
import html, os, re, shutil
import markdown

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "site", "dist")
APP_STORE = os.environ.get("APP_STORE_URL", "")  # set once the app is listed

shutil.rmtree(OUT, ignore_errors=True)
os.makedirs(os.path.join(OUT, "docs"))
page = open(os.path.join(ROOT, "site", "page.html")).read()


def write(path, title, body, description="Your coding agents, in your pocket."):
    full = os.path.join(OUT, path)
    os.makedirs(os.path.dirname(full), exist_ok=True)
    open(full, "w").write(page.replace("{{title}}", html.escape(title)).replace("{{description}}", html.escape(description)).replace("{{body}}", body))


def md(name):
    text = open(os.path.join(ROOT, "docs", name)).read()
    # Links between docs: reach.md -> /docs/reach, README.md -> /docs/
    text = re.sub(r"\]\((\w+)\.md(#[^)]*)?\)", lambda m: "](/docs/%s%s)" % ("" if m[1] == "README" else m[1], m[2] or ""), text)
    text = text.replace("](images/", "](/images/")
    body = markdown.markdown(text, extensions=["fenced_code", "tables", "toc"])
    title = re.match(r"# (.*)", text)[1]
    return title, body


for name in sorted(os.listdir(os.path.join(ROOT, "docs"))):
    if not name.endswith(".md"):
        continue
    title, body = md(name)
    if name == "privacy.md":
        write("privacy/index.html", "Privacy · Handy", '<article class="doc">' + body + "</article>")
        continue
    slug = "" if name == "README.md" else name[:-3]
    write(os.path.join("docs", slug, "index.html"), title + " · Handy docs", '<article class="doc">' + body + "</article>")

write("index.html", "Handy: your coding agents, in your pocket", open(os.path.join(ROOT, "site", "index.html")).read())
write("support/index.html", "Support · Handy", '<article class="doc"><h1>Support</h1><p>Questions, bugs and ideas: '
      '<a href="https://github.com/yashanand1910/handy/issues">open an issue on GitHub</a>. The '
      '<a href="/docs/">docs</a> cover setting up agentd and pairing the app.</p></article>')
write("app/index.html", "Handy on the App Store",
      '<article class="doc"><h1>Handy on the App Store</h1><p>Coming soon. Meanwhile, the <a href="/docs/">docs</a> '
      'and <a href="https://github.com/yashanand1910/handy">source</a>.</p></article>' if not APP_STORE else
      f'<meta http-equiv="refresh" content="0; url={APP_STORE}"><p><a href="{APP_STORE}">App Store</a></p>')

shutil.copy(os.path.join(ROOT, "agentd", "install.sh"), os.path.join(OUT, "install"))
shutil.copytree(os.path.join(ROOT, "docs", "images"), os.path.join(OUT, "images"), dirs_exist_ok=True)
for f in ("icon.png", "social.png", "mark.svg"):
    shutil.copy(os.path.join(ROOT, "branding", f), os.path.join(OUT, f))
shutil.copy(os.path.join(ROOT, "site", "style.css"), os.path.join(OUT, "style.css"))
# Cloudflare static assets: the installer is a shell script
open(os.path.join(OUT, "_headers"), "w").write("/install\n  Content-Type: text/plain; charset=utf-8\n")
print("built", OUT)
