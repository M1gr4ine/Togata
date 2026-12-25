"""Offline checks. Run from the Togata repository root."""
import json
import runpy
from pathlib import Path
from unittest import TestCase, main

lib = runpy.run_path(str(Path(__file__).with_name("site-index.py")))
sites = [s for s in json.loads((lib["CONTENT"] / "sources.json").read_text("utf8")) if s.get("indexCategory")]


class DirectoryChecks(TestCase):
    def test_title(self):
        title = lib["extra_title_of"]
        self.assertEqual(title("影片2025（国语）", 2025), "影片")
        self.assertEqual(title("影片(2025)", 2025), "影片")
        self.assertEqual(title("影片2 2025", 2025), "影片2")
        self.assertEqual(title("影片2024", 2025), "影片2024")
        self.assertEqual(title("终结者2018", 2009), "终结者2018")
        self.assertEqual(title("2012", 2012), "2012")

    def test_candidate(self):
        movie = dict(vod_id=12, vod_name="国产电影", vod_duration="96分钟", vod_year="2025",
                     type_name="科幻片", vod_area="中国大陆", vod_remarks="HD", vod_class="",
                     vod_play_url="HD$https://example.org/p.m3u8")
        def accept(**changes):
            row = {**movie, **changes}
            return lib["extra_eligible"](row) and lib["candidate"](sites[0], row)

        card, timed = accept()
        self.assertEqual(card["genres"], ["科幻"])
        self.assertTrue(timed)
        self.assertFalse(accept(vod_duration="")[1])
        for changes in [
            dict(vod_name="试看片"), dict(vod_name="剧集"), dict(vod_name="电影名 预告"),
            dict(vod_sub="第一季"), dict(type_name="纪录片"), dict(vod_remarks="更新第03集"),
            dict(vod_name="https://电影.test"), dict(vod_remarks="TC"), dict(vod_total=2),
            dict(vod_pwd="password"), dict(vod_duration="59分钟"), dict(vod_year="0"),
            dict(vod_play_url=""), dict(vod_play_url="http://example.org/p.m3u8"),
            dict(vod_version="抢先版"), dict(vod_price=1), dict(pay=1), dict(vod_points_down=1), dict(vod_is_vip=1),
        ]:
            with self.subTest(changes=changes):
                self.assertFalse(accept(**changes))

    def test_snapshot(self):
        raw = lib["FILE"].read_bytes()
        index = json.loads(raw)
        self.assertLessEqual(len(raw), 2**21)
        lib["validate"](sites, index)
        self.assertEqual(raw, lib["render"](index))
        keys = {lib["key"](f) for s in index for f in s["films"]}
        self.assertGreaterEqual(len(keys), 10000)
        self.assertGreaterEqual(sum(y >= 2024 for _, y in keys), 4000)
        self.assertIn(("星际穿越", 2014), keys)
        self.assertIn(("10号舱里的女人", 2025), keys)
        for s in index:
            self.assertLessEqual(len(s["films"]), 20000)
            for f in s["films"]:
                self.assertTrue(lib["key"](f)[0])


if __name__ == "__main__":
    main()
