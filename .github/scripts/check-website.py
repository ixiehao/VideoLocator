from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import unquote, urlsplit
from xml.etree import ElementTree


ROOT = Path('website').resolve()
BASE = 'https://ixiehao.github.io/VideoLocator/'
ROUTES = {'en': '', 'zh-Hans': 'zh/', 'ja': 'ja/'}
ALTERNATES = {language: BASE + route for language, route in ROUTES.items()}
ALTERNATES['x-default'] = BASE
RELEASES = 'https://github.com/ixiehao/VideoLocator/releases/latest'


class Page(HTMLParser):
    def __init__(self, path):
        super().__init__()
        self.path = path
        self.language = None
        self.canonicals = []
        self.alternates = {}
        self.language_links = {}
        self.active_languages = []
        self.anchors = set()
        self.links = []
        self.h1_count = 0
        self.feed(path.read_text(encoding='utf-8'))

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if tag == 'html':
            self.language = attrs.get('lang')
        if tag == 'h1':
            self.h1_count += 1
        if 'id' in attrs:
            self.anchors.add(attrs['id'])
        if tag == 'link' and attrs.get('rel') == 'canonical':
            self.canonicals.append(attrs.get('href'))
        if tag == 'link' and attrs.get('rel') == 'alternate':
            self.alternates[attrs.get('hreflang')] = attrs.get('href')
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
        assert self.active_languages == [language], self.path
        assert set(self.language_links) == set(ROUTES), self.path
        assert self.links.count(RELEASES) >= 2, self.path
        for code, link in self.language_links.items():
            assert self.resolve_local(link) == (ROOT / ROUTES[code] / 'index.html'), link
        for link in self.links:
            if link.startswith('#'):
                assert unquote(link[1:]) in self.anchors, link
            self.resolve_local(link)


for language, route in ROUTES.items():
    Page(ROOT / route / 'index.html').check(language, route)
assert not any(path.is_symlink() for path in ROOT.rglob('*'))
locations = ElementTree.parse(ROOT / 'sitemap.xml').findall('.//{http://www.sitemaps.org/schemas/sitemap/0.9}loc')
assert {location.text for location in locations} == {BASE + route for route in ROUTES.values()}
print('English, Simplified Chinese and Japanese routes, links, assets, and sitemap verified.')
