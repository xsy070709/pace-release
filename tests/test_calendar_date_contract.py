import unittest
from unittest.mock import Mock

from calendar_sync.ics import IcsError, parse_ics
from calendar_sync.outlook import OutlookCalendar, OutlookError


def calendar(*properties, offset=None):
    zone = ([] if offset is None else [
        "BEGIN:VTIMEZONE", "TZID:Test/Fixed", "BEGIN:STANDARD", "DTSTART:19700101T000000",
        "TZOFFSETFROM:" + offset, "TZOFFSETTO:" + offset, "END:STANDARD", "END:VTIMEZONE"])
    lines = ["BEGIN:VCALENDAR", "VERSION:2.0", *zone, "BEGIN:VEVENT", "UID:fixture@example.invalid",
             "SUMMARY:Holiday", *properties, "END:VEVENT", "END:VCALENDAR"]
    return ("\r\n".join(lines) + "\r\n").encode("utf-8")


class IcsDateContractTests(unittest.TestCase):
    def test_all_day_dates_are_exclusive_and_keep_uid(self):
        for start, end, expected in [
            ("20261224", "20261225", ("2026-12-24", "2026-12-25")),
            ("20261230", "20270103", ("2026-12-30", "2027-01-03")),
        ]:
            with self.subTest(start=start):
                event, = parse_ics(calendar("DTSTART;VALUE=DATE:" + start,
                                           "DTEND;VALUE=DATE:" + end))
                self.assertEqual(event, {"uid": "fixture@example.invalid", "title": "Holiday",
                                         "all_day": True, "start": expected[0], "end": expected[1]})

    def test_cross_midnight_timed_event_uses_its_timezone(self):
        for offset, expected in [
            ("+0800", ("2026-12-31T15:30:00Z", "2026-12-31T16:30:00Z")),
            ("-0500", ("2027-01-01T04:30:00Z", "2027-01-01T05:30:00Z")),
        ]:
            with self.subTest(offset=offset):
                event, = parse_ics(calendar("DTSTART;TZID=Test/Fixed:20261231T233000",
                                           "DTEND;TZID=Test/Fixed:20270101T003000", offset=offset))
                self.assertEqual((event["start"], event["end"]), expected)
                self.assertFalse(event["all_day"])
                self.assertEqual(event["uid"], "fixture@example.invalid")

    def test_invalid_all_day_boundaries_are_rejected(self):
        for end in ("20261224", "20261223", "20261301"):
            with self.subTest(end=end), self.assertRaises(IcsError):
                parse_ics(calendar("DTSTART;VALUE=DATE:20261224", "DTEND;VALUE=DATE:" + end))
        with self.assertRaises(IcsError):
            parse_ics(calendar("DTSTART;VALUE=DATE:20261224", "DTEND:20261225T000000Z"))


class OutlookDateContractTests(unittest.TestCase):
    def setUp(self):
        self.adapter = OutlookCalendar("synthetic", "consumers", "source", "target")

    def round_trip(self, event):
        self.adapter._request = Mock(return_value={"id": "synthetic-id"})
        self.assertEqual(self.adapter.write_target_event(event, "synthetic-transaction"), "synthetic-id")
        payload = self.adapter._request.call_args.args[2]
        graph_event = {"id": "synthetic-id", "subject": payload["subject"],
                       "isAllDay": payload["isAllDay"], "start": payload["start"],
                       "end": payload["end"], "originalStartTimeZone": payload["start"]["timeZone"],
                       "originalEndTimeZone": payload["end"]["timeZone"]}
        self.adapter._request = Mock(return_value=graph_event)
        return self.adapter._event(graph_event)

    def test_all_day_round_trip_preserves_exclusive_dates_and_id(self):
        for start, end in [("2026-12-24", "2026-12-25"), ("2026-12-30", "2027-01-03")]:
            with self.subTest(start=start):
                result = self.round_trip({"title": "Holiday", "all_day": True, "start": start, "end": end})
                self.assertEqual(result, {"id": "synthetic-id", "title": "Holiday", "all_day": True,
                                          "start": start, "end": end})

    def test_timed_cross_midnight_round_trip_normalizes_offset(self):
        result = self.round_trip({"title": "Night", "all_day": False,
                                  "start": "2026-12-31T23:30:00+08:00",
                                  "end": "2027-01-01T00:30:00+08:00"})
        self.assertEqual(result, {"id": "synthetic-id", "title": "Night", "all_day": False,
                                  "start": "2026-12-31T15:30:00Z", "end": "2026-12-31T16:30:00Z"})

    def test_invalid_all_day_dates_are_rejected_before_request(self):
        self.adapter._request = Mock()
        for start, end in [("2026-12-24", "2026-12-24"), ("2026-12-24", "2026-12-23"),
                           ("20261224", "20261225"), ("2026-12-24T00:00:00Z", "2026-12-25")]:
            with self.subTest(start=start, end=end), self.assertRaises(OutlookError):
                self.adapter.write_target_event({"title": "Holiday", "all_day": True,
                                                 "start": start, "end": end}, "transaction")
        self.adapter._request.assert_not_called()


if __name__ == "__main__":
    unittest.main()
