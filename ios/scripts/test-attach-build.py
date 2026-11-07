#!/usr/bin/env python3
"""Exercise TestFlight attachment pagination without Apple or credentials."""
import copy
import importlib.util
import io
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
spec = importlib.util.spec_from_file_location("attach_build", HERE / "attach-build.py")
attach = importlib.util.module_from_spec(spec)
spec.loader.exec_module(attach)

BUILD = {"id": "BUILD", "attributes": {"version": "wanted", "processingState": "VALID"}}
GROUP = {"id": "GROUP", "attributes": {"isInternalGroup": True}}


def page(items, following=None):
    return {"data": items, "links": {"next": following}}


def link(path):
    return "https://api.appstoreconnect.apple.com/v1/" + path


class FakeClient:
    def __init__(self, responses):
        self.responses = responses
        self.gets = []
        self.posts = []

    def get(self, path):
        self.gets.append(path)
        return copy.deepcopy(self.responses[path])

    def post(self, path, body):
        self.posts.append((path, body))
        return {}


class AttachBuildTests(unittest.TestCase):
    def run_main(self, client):
        with patch.object(attach, "credentials", return_value=("unused", "unused", "unused")), \
                patch.object(attach, "Client", return_value=client), \
                patch.object(attach, "find_app", return_value="APP"), \
                patch.object(sys, "argv", ["attach-build.py", "--build", "wanted"]), \
                patch("sys.stdout", new_callable=io.StringIO):
            attach.main()

    def client(self, membership):
        return FakeClient({"apps/APP/builds?limit=200": page([BUILD]),
                           "apps/APP/betaGroups?limit=200": page([GROUP]),
                           "betaGroups/GROUP/builds?limit=200": membership})

    def test_finds_build_on_second_page(self):
        client = FakeClient({"apps/APP/builds?limit=200": page([], link("apps/APP/builds?cursor=two")),
                             "apps/APP/builds?cursor=two": page([BUILD])})
        self.assertEqual(attach.find_build(client, "APP", "wanted"), BUILD)

    def test_internal_group_may_be_on_second_page(self):
        client = FakeClient({"apps/APP/betaGroups?limit=200": page([], link("apps/APP/betaGroups?cursor=two")),
                             "apps/APP/betaGroups?cursor=two": page([GROUP])})
        self.assertEqual(attach.internal_group(client, "APP"), "GROUP")

    def test_existing_second_page_membership_does_not_post_again(self):
        client = self.client(page([], link("betaGroups/GROUP/builds?cursor=two")))
        client.responses["betaGroups/GROUP/builds?cursor=two"] = page([BUILD])
        self.run_main(client)
        self.assertEqual(client.posts, [])

    def test_new_membership_is_posted_once(self):
        client = self.client(page([]))
        self.run_main(client)
        self.assertEqual(client.posts, [("betaGroups/GROUP/relationships/builds",
                                       {"data": [{"type": "builds", "id": "BUILD"}]})])

    def test_first_page_build_still_works(self):
        self.assertEqual(attach.find_build(self.client(page([])), "APP", "wanted"), BUILD)

    def test_untrusted_next_url_stops_before_post(self):
        for following in ["https://example.invalid/v1/builds", "http://api.appstoreconnect.apple.com/v1/builds",
                          "https://api.appstoreconnect.apple.com.evil.invalid/v1/builds",
                          "https://user@api.appstoreconnect.apple.com/v1/builds",
                          "https://api.appstoreconnect.apple.com/v2/builds",
                          "https://api.appstoreconnect.apple.com/v1/builds#fragment"]:
            with self.subTest(following=following):
                client = self.client(page([], following))
                with self.assertRaises(attach.ASCError):
                    self.run_main(client)
                self.assertEqual(client.posts, [])

    def test_page_bound_stops_before_post(self):
        path = "betaGroups/GROUP/builds?limit=200"
        client = self.client(page([], link(path)))
        with self.assertRaises(attach.ASCError):
            self.run_main(client)
        self.assertLessEqual(client.gets.count(path), 20)
        self.assertEqual(client.posts, [])

    def test_repeated_ids_refused_before_attachment(self):
        client = self.client(page([BUILD], link("betaGroups/GROUP/builds?cursor=two")))
        client.responses["betaGroups/GROUP/builds?cursor=two"] = page([BUILD])
        with self.assertRaises(attach.ASCError):
            self.run_main(client)
        self.assertEqual(client.posts, [])

    def test_incomplete_total_refused_before_attachment(self):
        membership = page([])
        membership["meta"] = {"paging": {"total": 1}}
        client = self.client(membership)
        with self.assertRaises(attach.ASCError):
            self.run_main(client)
        self.assertEqual(client.posts, [])

    def test_changing_total_refused(self):
        first = page([BUILD], link("apps/APP/builds?cursor=two"))
        first["meta"] = {"paging": {"total": 2}}
        second = page([{"id": "SECOND", "attributes": {"version": "other"}}])
        second["meta"] = {"paging": {"total": 3}}
        client = FakeClient({"apps/APP/builds?limit=200": first,
                             "apps/APP/builds?cursor=two": second})
        with self.assertRaises(attach.ASCError):
            attach.rows(client, "apps/APP/builds")

    def test_large_complete_collection_follows_next(self):
        items = [{"id": str(i), "attributes": {"version": str(i)}} for i in range(201)]
        first = page(items[:200], link("apps/APP/builds?cursor=two"))
        first["meta"] = {"paging": {"total": 201}}
        second = page(items[200:])
        second["meta"] = {"paging": {"total": 201}}
        client = FakeClient({"apps/APP/builds?limit=200": first,
                             "apps/APP/builds?cursor=two": second})
        self.assertEqual(attach.rows(client, "apps/APP/builds"), items)
        self.assertEqual(client.gets, ["apps/APP/builds?limit=200", "apps/APP/builds?cursor=two"])

    def test_explicit_page_size_is_preserved(self):
        client = FakeClient({"apps/APP/builds?limit=1": page([BUILD])})
        self.assertEqual(attach.rows(client, "apps/APP/builds?limit=1"), [BUILD])
        self.assertEqual(client.gets, ["apps/APP/builds?limit=1"])

    def test_missing_build_remains_pending(self):
        client = FakeClient({"apps/APP/builds?limit=200": page([], link("apps/APP/builds?cursor=two")),
                             "apps/APP/builds?cursor=two": page([])})
        self.assertIsNone(attach.find_build(client, "APP", "wanted"))
        self.assertEqual(len(client.gets), 2)


if __name__ == "__main__":
    unittest.main()
