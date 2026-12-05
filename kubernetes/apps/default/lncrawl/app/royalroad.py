# -*- coding: utf-8 -*-
import json
import logging
import re
from typing import Any, List, Optional

from lncrawl.core import Chapter, LegacyCrawler, SearchResult, Volume

logger = logging.getLogger(__name__)
search_url = "https://www.royalroad.com/fictions/search?keyword=%s"

# Royal Road fiction ID (the number after /fiction/) -> volume strategy. The default is "author".
# "author": use the volumes of the author. A page with no author volumes becomes one volume.
#   The table rows (volumes of 100) are only for a page script with no chapters or bad data.
# "single": all chapters in one volume. Use it when the author volumes are wrong or not wanted.
# "title_marker": a chapter title with "(Book N Starts Here)" starts book N.
# "arc": one volume for each run of chapters with the same arc name, "Chapter N: <arc> (n)".
VOLUME_STRATEGIES = {
    21220: "single",  # Mother of Learning: the author has no volumes
    26675: "single",  # A Journey of Black and Red: the author has no volumes
    # The Bee Dungeon: the author volumes are stubbed books and notes compendiums.
    # The live chapters have no volume.
    74983: "single",
    139212: "arc",  # The Hundred Reigns: one volume for each story arc
    160377: "title_marker",  # The Gift of Loot: titles mark the books
}
UNGROUPED_TITLE = "Ungrouped chapters"
BOOK_MARKER = re.compile(r"\(\s*book\s+(\d+)\s+starts?\s+here\s*\)", re.IGNORECASE)
ARC_TITLE = re.compile(r"^(?:Chapter\s+\d+\s*:\s*)?(.*?)\s*(\(\d+\))?$", re.DOTALL)
TITLE_TAGS = re.compile(r"\[[^\]]*\]")
TITLE_TRAILING_GROUP = re.compile(r"\s*\([^()]*\)$")


def clean_title(title: str) -> str:
    # Authors put tags in the title, and the title names the sync folders and files.
    clean = " ".join(TITLE_TAGS.sub("", title).split())
    while TITLE_TRAILING_GROUP.search(clean):
        clean = TITLE_TRAILING_GROUP.sub("", clean)
    return clean or title.strip()


class RoyalRoadCrawler(LegacyCrawler):
    base_url = "https://www.royalroad.com/"

    def search_novel(self, query):
        query = query.lower().replace(" ", "+")
        soup = self.get_soup(search_url % query)
        results = []
        for a in soup.select("h2.fiction-title a[href]")[:5]:
            results.append(
                SearchResult(
                    title=a.text.strip(),
                    url=self.absolute_url(a["href"]),
                )
            )
        return results

    def read_novel_info(self):
        soup = self.get_soup(self.novel_url)

        self.novel_title = clean_title(soup.select_one(".fic-header h1").text)
        logger.info("Novel title: %s", self.novel_title)

        possible_cover = soup.select_one(".fic-header img.thumbnail[src]")
        if possible_cover:
            self.novel_cover = self.absolute_url(possible_cover["src"])
        logger.info("Novel cover: %s", self.novel_cover)

        self.novel_author = ", ".join(
            [a.text.strip() for a in soup.select('.fic-header a[href^="/profile/"]')]
        )
        logger.info("Novel author: %s", self.novel_author)

        self.novel_synopsis = self.cleaner.extract_contents(
            soup.select_one(".fiction-info .description .hidden-content")
        )
        logger.info("Novel synopsis: %s", self.novel_synopsis)

        self.novel_tags = [
            a.text.strip() for a in soup.select('.fiction-info .tags a[href^="/fictions/search"]')
        ]
        logger.info("Novel tags: %s", self.novel_tags)

        if self._read_volumes(soup):
            return

        for a in soup.select("#chapters .chapter-row td:first-child a[href]"):
            chap_id = len(self.chapters) + 1
            self.chapters.append(
                Chapter(
                    id=chap_id,
                    title=a.text.strip(),
                    url=self.absolute_url(a["href"]),
                )
            )

    @staticmethod
    def _script_array(soup, name: str) -> Optional[List[Any]]:
        """Parse the JSON array assigned to `window.<name>` in the page scripts."""
        pattern = re.compile(rf"window\.{name}\s*=\s*")
        for script in soup.find_all("script"):
            text = script.string or ""
            match = pattern.search(text)
            if not match:
                continue
            try:
                data, _ = json.JSONDecoder().raw_decode(text, match.end())
            except ValueError:
                return None
            return data if isinstance(data, list) else None
        return None

    def _read_volumes(self, soup) -> bool:
        """Fill volumes and chapters from the page script. Return False to use the table rows.

        The script lists every chapter, while the table can show only the first few.
        """
        raw_chapters = self._script_array(soup, "chapters")
        if not raw_chapters:
            return False

        fiction = re.search(r"/fiction/(\d+)", self.novel_url)
        strategy = VOLUME_STRATEGIES.get(int(fiction.group(1)) if fiction else 0, "author")
        try:
            chapters = sorted(raw_chapters, key=lambda c: c["order"])
            if strategy == "title_marker":
                grouped = self._volumes_from_title_marker(chapters)
            elif strategy == "arc":
                grouped = self._volumes_from_arc(chapters)
            elif strategy == "single":
                grouped = self._volumes_from_single(chapters)
            else:
                grouped = self._volumes_from_author(self._script_array(soup, "volumes"), chapters)
            if not grouped:
                return False
            titles, numbers = grouped
            result = [
                Chapter(
                    id=index,
                    volume=number,
                    title=c["title"].strip(),
                    url=self.absolute_url(c["url"]),
                )
                for index, (c, number) in enumerate(zip(chapters, numbers), 1)
            ]
        except (AttributeError, KeyError, TypeError) as e:
            logger.warning("Cannot read the volumes from the page script: %r", e)
            return False

        self.volumes.extend(Volume(id=index, title=t) for index, t in enumerate(titles, 1))
        self.chapters.extend(result)
        return True

    @staticmethod
    def _volumes_from_author(raw_volumes, chapters):
        """Use the volumes of the author. Chapters with no known volume go to a last volume.

        No author volumes (an empty list) gives one volume. A missing or bad list gives None.
        """
        if raw_volumes is None:
            return None
        if not raw_volumes:
            return RoyalRoadCrawler._volumes_from_single(chapters)
        ordered = sorted(raw_volumes, key=lambda v: v["order"])
        volume_ids = {v["id"]: index for index, v in enumerate(ordered, 1)}
        titles = [v.get("title") or "" for v in ordered]
        numbers = [volume_ids.get(c.get("volumeId")) for c in chapters]
        if None in numbers:
            titles.append(UNGROUPED_TITLE)
            numbers = [n or len(titles) for n in numbers]
        return titles, numbers

    @staticmethod
    def _volumes_from_single(chapters):
        """Put every chapter in one volume."""
        return ["Volume 1"], [1] * len(chapters)

    @staticmethod
    def _volumes_from_title_marker(chapters):
        """Start book N at each chapter whose title says "(Book N Starts Here)"."""
        books = {}  # book number -> volume number
        numbers = []
        book = 1
        found = False
        for c in chapters:
            marker = BOOK_MARKER.search(c["title"])
            if marker:
                book = int(marker.group(1))
                found = True
            numbers.append(books.setdefault(book, len(books) + 1))
        if not found:
            return None
        return [f"Book {book}" for book in books], numbers

    @staticmethod
    def _volumes_from_arc(chapters):
        """Start a volume when the arc name of a "Chapter N: <arc> (n)" title changes.

        A chapter with no "(n)" suffix is an interlude and joins the volume before it.
        """
        titles = []
        numbers = []
        found = False
        for c in chapters:
            match = ARC_TITLE.match(c["title"].strip())
            arc, suffix = match.group(1), match.group(2)
            found = found or bool(suffix)
            if not titles or (suffix and arc != titles[-1]):
                titles.append(arc)
            numbers.append(len(titles))
        return (titles, numbers) if found else None

    def download_chapter_body(self, chapter):
        soup = self.get_soup(chapter["url"])

        possible_title = soup.select_one("h2")
        if possible_title and "Chapter" in possible_title.text:
            chapter["title"] = possible_title.text.strip()

        hidden_class = ""
        for style in soup.select("head > style"):
            clean_text = re.sub(r"[\n\s]+", "", style.text.strip(), re.MULTILINE)
            matches = re.findall(r"(.[\d\w]+)\{display:none;speak:never;\}", clean_text)
            if matches:
                hidden_class = ",".join(matches)
                break

        contents = soup.select_one(".chapter .chapter-content")
        if hidden_class:
            for p in contents.select(hidden_class):
                p.decompose()

        self.cleaner.clean_contents(contents)
        return str(contents)
