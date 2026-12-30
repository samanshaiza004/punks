"""python -m unittest discover tools"""
import hashlib
import os
import tempfile
import unittest

import design_review as review
from design_fixture import generate


def digest(root):
    found = {}
    for folder, _, files in os.walk(root):
        for name in files:
            path = os.path.join(folder, name)
            with open(path, "rb") as f:
                found[os.path.relpath(path, root)] = hashlib.sha256(f.read()).hexdigest()
    return found


class Fixture(unittest.TestCase):
    def test_same_bytes_every_run_and_small(self):
        with tempfile.TemporaryDirectory() as a, tempfile.TemporaryDirectory() as b:
            generate(a)
            generate(b)
            self.assertEqual(digest(a), digest(b))
            size = sum(os.path.getsize(os.path.join(f, n)) for f, _, names in os.walk(a) for n in names)
            self.assertLess(size, 40 * 1024 * 1024)
            for folder, _, _ in review.SCENES.values():
                if folder is not None:
                    self.assertTrue(os.path.isdir(os.path.join(a, folder)), folder)


def node(ident, parent, kind="Button", bounds=(0, 0, 10, 10), **more):
    return {"id": ident, "parent": parent, "kind": kind, "bounds": list(bounds),
            "clip": [0, 0, 100, 100], **more}


def semantic(ident, node_id, name, role="Button", actions=("Press",)):
    return {"id": ident, "node": node_id, "role": role, "name": name, "actions": list(actions), "states": []}


def tree(nodes, semantics):
    return {"viewport": [100, 100], "nodes": nodes, "semantics": semantics,
            "focus": {"semantic": None, "visible": False},
            "frame": {"motion_active": False, "wake_pending": False}}


class Metrics(unittest.TestCase):
    def test_rows_overlaps_names_and_ghosts(self):
        sample = tree(
            [node("list", None, "Scroll_Region", (0, 0, 100, 40), key="audio-results"),
             node("row1", "list", bounds=(0, 0, 100, 30)),
             node("row2", "list", bounds=(0, 30, 100, 30), clip=[0, 0, 100, 40]),
             node("a", None, bounds=(0, 50, 20, 20)), node("b", None, bounds=(10, 50, 20, 20)),
             node("off", None, bounds=(90, 80, 20, 10))],
            [semantic("1", "row1", "one"), semantic("2", "row2", "two"), semantic("3", "a", "A"),
             semantic("4", "b", ""), semantic("5", "off", "Off"), semantic("6", None, "gone")])
        found = review.metrics(sample)
        self.assertEqual(found["visible_result_rows"], 1)
        self.assertEqual(found["results_height_share"], 0.4)
        self.assertEqual(found["overlapping_controls"], [["A", ""]])
        self.assertEqual(found["unnamed_controls"], ["Button"])
        self.assertEqual(found["controls_outside_window"], ["Off"])
        self.assertEqual(found["ghost_semantics"], ["Button gone"])

    def test_compare_finds_added_removed_and_moved(self):
        before = tree([], [semantic("1", None, "kept") | {"bounds": [0, 0, 5, 5]}, semantic("2", None, "old")])
        after = tree([], [semantic("9", None, "kept") | {"bounds": [0, 9, 5, 5]}, semantic("8", None, "new")])
        diff = review.diff_trees(before, after)
        self.assertEqual(diff["added"], ['Button "new"'])
        self.assertEqual(diff["removed"], ['Button "old"'])
        self.assertEqual([m["element"] for m in diff["moved"]], ['Button "kept"'])


class Plan(unittest.TestCase):
    def test_required_matrix(self):
        jobs = review.plan(list(review.SCENES), "required")
        self.assertEqual(len(jobs), len(review.SCENES) + len(review.VARIED_SCENES) * len(review.REQUIRED))
        self.assertEqual(len(review.plan(["library"], "full")), 1 + len(review.REQUIRED) + len(review.FULL))
        self.assertEqual(len({review.variant_id(*job) for job in jobs}), len(jobs))


if __name__ == "__main__":
    unittest.main()
