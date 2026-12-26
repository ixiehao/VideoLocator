from html.parser import HTMLParser
from pathlib import Path
from struct import unpack
from urllib.parse import unquote, urlsplit
from xml.etree import ElementTree


ROOT = Path('website').resolve()
BASE = 'https://ixiehao.github.io/VideoLocator/'
ROUTES = {'en': '', 'zh-Hans': 'zh/', 'ja': 'ja/'}
ALTERNATES = {language: BASE + route for language, route in ROUTES.items()}
ALTERNATES['x-default'] = BASE
RELEASES = 'https://github.com/ixiehao/VideoLocator/releases/latest'
SHARE_IMAGES = {'en': 'share-find-videos-en.png', 'zh-Hans': 'share-find-videos-zh.png', 'ja': 'share-find-videos-ja.png'}

README_LOCALES = {'en': '', 'zh': '.zh-CN', 'fr': '.fr', 'ru': '.ru', 'es': '.es', 'ja': '.ja', 'ko': '.ko'}


def check_share_image(share_name):
    with (ROOT / 'assets' / share_name).open('rb') as image:
        header = image.read(24)
    assert header[:16] == b'\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR', share_name
    assert unpack('>II', header[16:24]) == (1200, 630), share_name


class Page(HTMLParser):
    def __init__(self, path):
        super().__init__()
        self.path = path
        self.language = None
        self.canonicals = []
        self.alternates = {}
        self.markdown_links = []
        self.describedby = []
        self.language_links = {}
        self.active_languages = []
        self.anchors = set()
        self.links = []
        self.h1_count = 0
        self.metadata = {}
        self.images = []
        self.feed(path.read_text(encoding='utf-8'))

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if tag == 'html':
            self.language = attrs.get('lang')
        if tag == 'h1':
            self.h1_count += 1
        if tag == 'meta':
            key = attrs.get('property') or attrs.get('name')
            if key:
                self.metadata[key] = attrs['content']
        if tag == 'img':
            self.images.append(attrs)
        if 'id' in attrs:
            self.anchors.add(attrs['id'])
        if tag == 'link' and attrs.get('rel') == 'canonical':
            self.canonicals.append(attrs.get('href'))
        if tag == 'link' and attrs.get('rel') == 'alternate':
            if 'hreflang' in attrs:
                self.alternates[attrs['hreflang']] = attrs.get('href')
            elif attrs.get('type') == 'text/markdown':
                self.markdown_links.append(attrs.get('href'))
        if tag == 'link' and attrs.get('rel') == 'describedby':
            self.describedby.append((attrs.get('type'), attrs.get('href')))
        if tag == 'a' and 'hreflang' in attrs:
            self.language_links[attrs['hreflang']] = attrs['href']
            if attrs.get('aria-current') == 'page':
                self.active_languages.append(attrs['hreflang'])
        self.links.extend(attrs[key] for key in ('href', 'src') if key in attrs)
        if 'srcset' in attrs:
            self.links.extend(item.split()[0] for item in attrs['srcset'].split(',') if item.strip())

    def resolve_local(self, link):
        url = urlsplit(link)
        if url.scheme or url.netloc:
            return None
        path = unquote(url.path)
        target = (self.path.parent / path).resolve() if path else self.path
        if target.is_dir():
            target /= 'index.html'
        if not target.is_relative_to(ROOT) or not target.is_file():
            raise ValueError(f'{self.path.relative_to(ROOT)} has an invalid local link {link}')
        return target

    def check(self, language, route):
        assert self.language == language and self.h1_count == 1, self.path
        assert self.canonicals == [BASE + route] and self.alternates == ALTERNATES, self.path
        assert self.markdown_links == [BASE + route + 'index.md'], self.path
        assert self.describedby == [('text/plain', BASE + 'llms.txt')], self.path
        assert self.active_languages == [language], self.path
        assert set(self.language_links) == set(ROUTES), self.path
        assert self.links.count(RELEASES) >= 2, self.path
        for code, link in self.language_links.items():
            assert self.resolve_local(link) == (ROOT / ROUTES[code] / 'index.html'), link
        for link in self.links:
            if link.startswith('#'):
                assert unquote(link[1:]) in self.anchors, link
            self.resolve_local(link)
        self.check_images(language)

    def check_images(self, language):
        share_name = SHARE_IMAGES[language]
        share_url = BASE + 'assets/' + share_name
        expected = {
            'og:image': share_url,
            'og:image:secure_url': share_url,
            'og:image:type': 'image/png',
            'og:image:width': '1200',
            'og:image:height': '630',
            'twitter:card': 'summary_large_image',
            'twitter:image': share_url,
            'twitter:title': self.metadata['og:title'],
            'twitter:description': self.metadata['og:description'],
        }
        for key, value in expected.items():
            assert self.metadata.get(key) == value, (self.path, key)
        assert self.metadata['og:image:alt'].strip()
        assert self.metadata['twitter:image:alt'] == self.metadata['og:image:alt']
        check_share_image(share_name)

        for image in self.images:
            assert int(image.get('width', 0)) > 0 and int(image.get('height', 0)) > 0, image
            assert 'alt' in image, image
        high_priority = [image for image in self.images if image.get('fetchpriority') == 'high']
        assert len(high_priority) == 1 and high_priority[0].get('loading') != 'lazy', self.path
        responsive = [image for image in self.images if 'srcset' in image]
        assert high_priority[0] in responsive and len(responsive) == 4, self.path
        for image in responsive:
            assert image.get('sizes'), image
            if image != high_priority[0]:
                assert image.get('loading') == 'lazy', image


for language, route in ROUTES.items():
    Page(ROOT / route / 'index.html').check(language, route)
for locale, suffix in README_LOCALES.items():
    share_name = f'share-find-videos-{locale}.png'
    check_share_image(share_name)
    readme = ROOT.parent / 'README.md' if not suffix else ROOT.parent / 'docs' / 'i18n' / f'README{suffix}.md'
    parser = Page(readme)
    assert any(image.get('src') == f'{"../../" if suffix else ""}website/assets/{share_name}' and image.get('alt') for image in parser.images), readme
assert not any(path.is_symlink() for path in ROOT.rglob('*'))
locations = ElementTree.parse(ROOT / 'sitemap.xml').findall('.//{http://www.sitemaps.org/schemas/sitemap/0.9}loc')
assert {location.text for location in locations} == {BASE + route for route in ROUTES.values()}
llms = (ROOT / 'llms.txt').read_text(encoding='utf-8')
for route in ROUTES.values():
    markdown = ROOT / route / 'index.md'
    assert markdown.is_file() and BASE + route + 'index.md' in llms, markdown
print('English, Simplified Chinese and Japanese routes, links, images, share metadata, sitemap, and Markdown mirrors verified.')
