"""Tests for finding and loading the sqlite-vec extension."""

import os
import unittest
from types import SimpleNamespace
from unittest.mock import MagicMock, patch

from frigate.db import sqlitevecq
from frigate.db.sqlitevecq import (
    DEFAULT_SQLITE_VEC_PATH,
    SqliteVecQueueDatabase,
    find_sqlite_vec_path,
)


class TestFindSqliteVecPath(unittest.TestCase):
    def test_env_var_wins(self) -> None:
        with patch.dict(os.environ, {"FRIGATE_SQLITE_VEC_PATH": "/opt/vec/vec0"}):
            self.assertEqual(find_sqlite_vec_path(), "/opt/vec/vec0")

    def test_image_extension_is_used_when_present(self) -> None:
        with (
            patch.dict(os.environ, {"FRIGATE_SQLITE_VEC_PATH": ""}),
            patch.object(
                sqlitevecq.os.path,
                "exists",
                side_effect=lambda p: p == f"{DEFAULT_SQLITE_VEC_PATH}.so",
            ),
        ):
            self.assertEqual(find_sqlite_vec_path(), DEFAULT_SQLITE_VEC_PATH)

    def test_python_package_is_used_when_image_extension_is_missing(self) -> None:
        package = SimpleNamespace(loadable_path=lambda: "/site-packages/vec0")

        with (
            patch.dict(os.environ, {"FRIGATE_SQLITE_VEC_PATH": ""}),
            patch.object(sqlitevecq.os.path, "exists", return_value=False),
            patch.dict("sys.modules", {"sqlite_vec": package}),
        ):
            self.assertEqual(find_sqlite_vec_path(), "/site-packages/vec0")

    def test_default_when_nothing_is_installed(self) -> None:
        with (
            patch.dict(os.environ, {"FRIGATE_SQLITE_VEC_PATH": ""}),
            patch.object(sqlitevecq.os.path, "exists", return_value=False),
            patch.dict("sys.modules", {"sqlite_vec": None}),
        ):
            self.assertEqual(find_sqlite_vec_path(), DEFAULT_SQLITE_VEC_PATH)


class TestLoadVecExtension(unittest.TestCase):
    def test_sqlite3_without_extension_loading_disables_vec(self) -> None:
        db = SqliteVecQueueDatabase.__new__(SqliteVecQueueDatabase)
        db.load_vec_extension = True
        db.sqlite_vec_path = DEFAULT_SQLITE_VEC_PATH
        # a connection from a sqlite3 module built without loadable extensions
        conn = MagicMock(spec=["load_extension", "OperationalError"])

        with self.assertLogs("frigate.db.sqlitevecq", level="ERROR"):
            db._load_vec_extension(conn)

        self.assertFalse(db.load_vec_extension)
        conn.load_extension.assert_not_called()


if __name__ == "__main__":
    unittest.main()
