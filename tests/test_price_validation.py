"""Тесты проверки цены и полей позиции меню (без подключения к Supabase).

Запуск из папки проекта:  python3.12 -m unittest discover -s tests -v
"""

import sys
import unittest
from decimal import Decimal
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import db  # noqa: E402
from db import AppError, check_menu_item, parse_price, to_money  # noqa: E402


class ParsePriceTest(unittest.TestCase):
    def test_valid_formats(self):
        cases = {
            "450": Decimal("450.00"),
            "450.5": Decimal("450.50"),
            "450,50": Decimal("450.50"),
            " 1 200 ": Decimal("1200.00"),
            "1 200,99": Decimal("1200.99"),
            "99999999.99": db.MAX_PRICE,
        }
        for text, expected in cases.items():
            with self.subTest(text=text):
                self.assertEqual(parse_price(text), expected)

    def test_invalid(self):
        for text in ["", "   ", "abc", "-5", "1.234", "1e3", "0", "0,00", "100000000"]:
            with self.subTest(text=text):
                with self.assertRaises(AppError) as cm:
                    parse_price(text)
                self.assertEqual(cm.exception.code, "invalid")


class CheckMenuItemTest(unittest.TestCase):
    def test_strips_and_returns_decimal(self):
        self.assertEqual(check_menu_item("  Плов ", " Горячее ", "450"),
                         ("Плов", "Горячее", Decimal("450.00")))

    def test_length_limits(self):
        check_menu_item("а" * 100, "к" * 50, "1")  # граница — допустимо
        for name, cat in [("", "к"), ("а" * 101, "к"), ("а", ""), ("а", "к" * 51)]:
            with self.subTest(name=len(name), cat=len(cat)):
                with self.assertRaises(AppError):
                    check_menu_item(name, cat, "1")


class ToMoneyTest(unittest.TestCase):
    def test_float_has_no_rounding_noise(self):
        self.assertEqual(to_money(0.1 + 0.2), Decimal("0.30"))
        self.assertEqual(to_money(450), Decimal("450.00"))


if __name__ == "__main__":
    unittest.main()
