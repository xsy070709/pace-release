import io
import json
import time
import unittest
from unittest.mock import Mock
from urllib.error import HTTPError

from calendar_sync.outlook import OutlookCalendar, OutlookError, _graph_url


class OutlookTests(unittest.TestCase):
    def setUp(self):
        self.calendar = OutlookCalendar("client-id", "consumers", "source/id", "target/id")

    def event(self, **changes):
        value = {"id": "event-one", "subject": "中文日程", "isAllDay": False,
                 "start": {"dateTime": "2026-11-23T01:00:00.1250000", "timeZone": "UTC"},
                 "end": {"dateTime": "2026-11-23T01:30:00.0000000", "timeZone": "UTC"},
                 "type": "singleInstance", "isCancelled": False, "attendees": []}
        value.update(changes)
        return value

    def test_timed_conversion_and_source_filter(self):
        self.calendar._request = Mock(return_value={"value": [self.event(), self.event(type="seriesMaster"),
            self.event(isCancelled=True), self.event(attendees=[{"emailAddress": {"address": "fixture@example.invalid"}}])]})
        events = self.calendar.list_source_events()
        self.assertEqual(events, [{"id": "event-one", "title": "中文日程", "all_day": False,
                                   "start": "2026-11-23T01:00:00.125000Z", "end": "2026-11-23T01:30:00Z"}])
        self.assertIn("/calendars/source%2Fid/events?", self.calendar._request.call_args.args[1])

    def test_utc_all_day_keeps_original_date(self):
        listed = self.event(isAllDay=True, originalStartTimeZone="UTC", originalEndTimeZone="UTC",
                            start={"dateTime": "2026-11-24T00:00:00", "timeZone": "UTC"},
                            end={"dateTime": "2026-11-25T00:00:00", "timeZone": "UTC"})
        self.calendar._request = Mock(return_value={"value": [listed]})
        event, = self.calendar.list_source_events()
        self.assertEqual((event["start"], event["end"]), ("2026-11-24", "2026-11-25"))
        self.calendar._request.assert_called_once()
        self.calendar._request = Mock(return_value={"id": "mirror"})
        self.calendar.write_target_event(event, "stable-id")
        payload = self.calendar._request.call_args.args[2]
        self.assertEqual(payload["start"], {"dateTime": "2026-11-24T00:00:00", "timeZone": "China Standard Time"})

    def test_far_east_all_day_uses_original_timezone(self):
        listed = self.event(isAllDay=True, originalStartTimeZone="Line Islands Standard Time",
                            originalEndTimeZone="Line Islands Standard Time",
                            start={"dateTime": "2026-11-23T10:00:00", "timeZone": "UTC"},
                            end={"dateTime": "2026-11-24T10:00:00", "timeZone": "UTC"})
        original = self.event(isAllDay=True,
                             start={"dateTime": "2026-11-24T00:00:00", "timeZone": "Line Islands Standard Time"},
                             end={"dateTime": "2026-11-25T00:00:00", "timeZone": "Line Islands Standard Time"})
        self.calendar._request = Mock(side_effect=[{"value": [listed]}, original])
        self.assertEqual(self.calendar.list_source_events()[0]["start"], "2026-11-24")

    def test_creation_retries_keep_transaction_and_update_omits_it(self):
        self.calendar._request = Mock(return_value={"id": "mirror/id"})
        event = {"title": "Review", "all_day": False,
                 "start": "2026-11-23T09:00:00.125+08:00", "end": "2026-11-23T09:30:00+08:00"}
        for _ in range(2):
            self.assertEqual(self.calendar.write_target_event(event, "fixed-transaction"), "mirror/id")
        payloads = [call.args[2] for call in self.calendar._request.call_args_list]
        self.assertEqual(payloads[0], payloads[1])
        self.assertEqual(payloads[0]["transactionId"], "fixed-transaction")
        self.assertNotIn("attendees", payloads[0])
        self.assertEqual(payloads[0]["start"]["dateTime"], "2026-11-23T01:00:00.125000")
        self.calendar.write_target_event(event, "fixed-transaction", "mirror/id")
        method, path, payload = self.calendar._request.call_args.args
        self.assertEqual(method, "PATCH")
        self.assertTrue(path.endswith("/events/mirror%2Fid"))
        self.assertNotIn("transactionId", payload)

    def test_pages_are_followed_and_host_is_checked(self):
        next_url = "https://graph.microsoft.com/v1.0/me/calendars?$skiptoken=next"
        self.calendar._request = Mock(side_effect=[{"value": [{"id": "1", "name": "Source", "canEdit": True}],
                                                        "@odata.nextLink": next_url},
                                                  {"value": [{"id": "2", "name": "Receiving", "canEdit": True}]}])
        self.assertEqual([item["id"] for item in self.calendar.list_calendars()], ["1", "2"])
        self.calendar._request = Mock(return_value={"value": [], "@odata.nextLink": "https://attacker.invalid/token"})
        with self.assertRaises(OutlookError):
            self.calendar.list_calendars()
        self.assertEqual(self.calendar._request.call_count, 1)
        for url in ["https://graph.microsoft.com.attacker.invalid/v1.0/me/events",
                    "https://user@graph.microsoft.com/v1.0/me/events", "https://graph.microsoft.com:444/v1.0/me/events"]:
            with self.assertRaises(OutlookError):
                _graph_url(url)

    def test_graph_errors_include_code_without_sensitive_message(self):
        self.calendar._token = Mock(return_value="private-token")
        self.calendar._opener.open = Mock(side_effect=HTTPError("url", 403, "Forbidden", {}, io.BytesIO(
            json.dumps({"error": {"code": "ErrorAccessDenied", "message": "private-token source-title"}}).encode())))
        with self.assertRaisesRegex(OutlookError, "Graph HTTP 403: ErrorAccessDenied") as failure:
            self.calendar.list_calendars()
        self.assertNotIn("private-token", str(failure.exception))
        self.assertNotIn("source-title", str(failure.exception))
        request = self.calendar._opener.open.call_args.args[0]
        self.assertIn('IdType="ImmutableId"', request.headers["Prefer"])
        self.assertEqual(self.calendar._opener.open.call_args.kwargs["timeout"], 10)

    def test_device_login_is_polled_once_without_exposing_device_code(self):
        self.calendar._app = Mock()
        self.calendar._app.initiate_device_flow.return_value = {
            "device_code": "private-device-code", "user_code": "DISPLAY-CODE", "verification_uri": "https://microsoft.com/devicelogin",
            "expires_at": time.time() + 60, "expires_in": 60, "interval": 5}
        result = self.calendar.begin_login()
        self.assertNotIn("device_code", result)
        self.assertEqual(result["interval"], 5)
        self.calendar._app.acquire_token_by_device_flow.return_value = {"error": "authorization_pending"}
        self.assertFalse(self.calendar.poll_login())
        self.assertFalse(self.calendar.poll_login())
        self.assertEqual(self.calendar._app.acquire_token_by_device_flow.call_count, 1)
        self.calendar._next_poll = 0
        self.calendar._app.acquire_token_by_device_flow.return_value = {"access_token": "private-token"}
        self.assertTrue(self.calendar.poll_login())

    def test_device_login_declined_or_expired_returns_an_error(self):
        self.calendar._app = Mock()
        self.calendar._flow = {"expires_at": time.time() + 60, "interval": 5}
        self.calendar._app.acquire_token_by_device_flow.return_value = {"error": "authorization_declined"}
        with self.assertRaisesRegex(OutlookError, "authorization_declined"):
            self.calendar.poll_login()
        self.calendar._flow = {"expires_at": time.time() - 1}
        with self.assertRaisesRegex(OutlookError, "expired"):
            self.calendar.poll_login()

    def test_empty_title_and_zero_duration_are_preserved(self):
        event = self.event(subject=None)
        event["end"] = event["start"].copy()
        self.calendar._request = Mock(return_value={"value": [event]})
        normalized, = self.calendar.list_source_events()
        self.assertEqual(normalized["title"], "")
        self.assertEqual(normalized["start"], normalized["end"])
        self.calendar._request = Mock(return_value={"id": "mirror"})
        self.calendar.write_target_event(normalized, "zero-duration")
        payload = self.calendar._request.call_args.args[2]
        self.assertEqual(payload["start"], payload["end"])


if __name__ == "__main__":
    unittest.main()
