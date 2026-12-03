"""Tests for OpenBao AppRole bound address filters."""

from __future__ import annotations

import unittest

from ansible.errors import AnsibleFilterError
from load_source import load_source

bound_cidrs = load_source("ansible/filter_plugins/openbao_bound_cidrs.py")
openbao_bound_cidr_problems = bound_cidrs.openbao_bound_cidr_problems
openbao_token_bound_cidrs = bound_cidrs.openbao_token_bound_cidrs


class OpenBaoBoundCidrsTests(unittest.TestCase):
    def test_canonical_networks_have_no_problems(self) -> None:
        self.assertEqual(
            openbao_bound_cidr_problems(
                [
                    "192.0.2.10/32",
                    "2001:db8::10/128",
                    "2001:db8::/32",
                    "198.51.100.0/24",
                    "fd7a:115c:a1e0::1331:b62f/128",
                ]
            ),
            [],
        )

    def test_problems_preserve_input_order(self) -> None:
        self.assertEqual(
            openbao_bound_cidr_problems(
                [
                    "192.0.2.10/32",
                    "10.0.0.1/8",
                    "2001:DB8::7/128",
                    "198.51.100.7",
                    "not-an-address",
                    7,
                ]
            ),
            ["10.0.0.1/8", "2001:DB8::7/128", "198.51.100.7", "not-an-address", "7"],
        )

    def test_problems_continue_after_non_string(self) -> None:
        self.assertEqual(
            openbao_bound_cidr_problems([7, "10.0.0.1/8", "192.0.2.10/32"]),
            ["7", "10.0.0.1/8"],
        )

    def test_problems_require_a_list(self) -> None:
        with self.assertRaises(AnsibleFilterError) as raised:
            openbao_bound_cidr_problems("192.0.2.10/32")
        self.assertEqual(
            str(raised.exception), "openbao bound addresses must be a list"
        )

    def test_token_hosts_lose_only_their_full_prefix(self) -> None:
        self.assertEqual(
            openbao_token_bound_cidrs(
                [
                    "192.0.2.10/32",
                    "2001:db8::/32",
                    "198.51.100.0/24",
                    "2001:db8::10/128",
                ]
            ),
            ["192.0.2.10", "2001:db8::/32", "198.51.100.0/24", "2001:db8::10"],
        )

    def test_token_filter_refuses_first_bad_entry(self) -> None:
        with self.assertRaises(AnsibleFilterError) as raised:
            openbao_token_bound_cidrs(["192.0.2.10/32", "10.0.0.1/8"])
        self.assertEqual(
            str(raised.exception),
            "openbao bound address 10.0.0.1/8 is not a network in canonical form",
        )

    def test_token_filter_accepts_empty_list(self) -> None:
        self.assertEqual(openbao_token_bound_cidrs([]), [])

    def test_token_filter_requires_a_list(self) -> None:
        for value in ("192.0.2.10/32", ("192.0.2.10/32",)):
            with (
                self.subTest(value=value),
                self.assertRaises(AnsibleFilterError) as raised,
            ):
                openbao_token_bound_cidrs(value)
            self.assertEqual(
                str(raised.exception), "openbao bound addresses must be a list"
            )

    def test_filters_are_exposed(self) -> None:
        filters = bound_cidrs.FilterModule().filters()
        self.assertEqual(filters["openbao_bound_cidr_problems"](["192.0.2.10/32"]), [])
        self.assertEqual(
            filters["openbao_token_bound_cidrs"](["192.0.2.10/32"]), ["192.0.2.10"]
        )
