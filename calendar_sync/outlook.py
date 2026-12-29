"""Read Outlook source events and maintain a separate receiving calendar."""

from __future__ import annotations

import json
import re
import threading
import time
from datetime import date, datetime, time as day_time, timezone
from urllib.error import HTTPError, URLError
from urllib.parse import quote, urlencode, urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener


class OutlookError(RuntimeError):
    """An Outlook operation failed without exposing account data or credentials."""


class _NoRedirects(HTTPRedirectHandler):
    def redirect_request(self, request, response, code, message, headers, new_url):
        return None


def _safe_code(value: object) -> str:
    return value if isinstance(value, str) and re.fullmatch(r"[\w.-]{1,100}", value) else "UnknownError"


def _graph_url(path: str) -> str:
    url = path if path.startswith("https://") else "https://graph.microsoft.com/v1.0" + path
    parsed = urlsplit(url)
    try:
        valid_port = parsed.port in (None, 443)
    except ValueError:
        valid_port = False
    if (parsed.scheme != "https" or parsed.hostname != "graph.microsoft.com"
            or parsed.username is not None or parsed.password is not None
            or not valid_port or not parsed.path.startswith("/v1.0/") or parsed.fragment):
        raise OutlookError("Graph returned an invalid request URL")
    return url


def _moment(value: object) -> datetime:
    if not isinstance(value, str):
        raise OutlookError("Event contains an invalid timestamp")
    try:
        result = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        raise OutlookError("Event contains an invalid timestamp") from None
    if result.tzinfo is None:
        raise OutlookError("Event timestamp is missing its timezone")
    return result.astimezone(timezone.utc)


class OutlookCalendar:
    """Graph adapter with an in-memory MSAL cache and explicit device login."""

    def __init__(self, client_id: str, tenant: str, source_calendar: str = "", target_calendar: str = ""):
        if not client_id or not re.fullmatch(r"[A-Za-z0-9.-]+", tenant):
            raise OutlookError("A client ID and valid Microsoft tenant are required")
        self.client_id = client_id
        self.tenant = tenant
        self.source_calendar = source_calendar
        self.target_calendar = target_calendar
        self._app = None
        self._flow = None
        self._next_poll = 0.0
        self._lock = threading.RLock()
        self._opener = build_opener(_NoRedirects())

    def _application(self):
        if self._app is None:
            try:
                import msal
            except ImportError:
                raise OutlookError("Install the msal package to connect Outlook") from None
            try:
                self._app = msal.PublicClientApplication(
                    self.client_id,
                    authority="https://login.microsoftonline.com/" + self.tenant,
                    timeout=10,
                )
            except Exception:
                raise OutlookError("Microsoft authentication could not be initialized") from None
        return self._app

    def begin_login(self) -> dict:
        """Return displayable device-login instructions, keeping device_code private."""
        with self._lock:
            try:
                result = self._application().initiate_device_flow(scopes=["Calendars.ReadWrite"])
            except OutlookError:
                raise
            except Exception:
                raise OutlookError("Microsoft login request failed") from None
            if "device_code" not in result:
                raise OutlookError("Microsoft login failed: " + _safe_code(result.get("error")))
            self._flow = result
            self._next_poll = 0.0
            return {key: result[key] for key in
                    ("message", "user_code", "verification_uri", "expires_in", "interval") if key in result}

    def poll_login(self) -> bool:
        """Make at most one token request, returning False while login is pending."""
        with self._lock:
            if self._flow is None:
                raise OutlookError("Start Microsoft login first")
            if time.time() >= self._flow.get("expires_at", 0):
                self._flow = None
                raise OutlookError("Microsoft login expired")
            if time.monotonic() < self._next_poll:
                return False
            try:
                result = self._application().acquire_token_by_device_flow(
                    self._flow, exit_condition=lambda flow: True)
            except Exception:
                raise OutlookError("Microsoft login poll failed") from None
            self._next_poll = time.monotonic() + self._flow.get("interval", 5)
            if "access_token" in result:
                self._flow = None
                return True
            if result.get("error") in ("authorization_pending", "slow_down"):
                return False
            self._flow = None
            raise OutlookError("Microsoft login failed: " + _safe_code(result.get("error")))

    def _token(self) -> str:
        with self._lock:
            try:
                app = self._application()
                accounts = app.get_accounts()
                result = app.acquire_token_silent(["Calendars.ReadWrite"], account=accounts[0]) if accounts else None
            except OutlookError:
                raise
            except Exception:
                raise OutlookError("Microsoft token refresh failed") from None
            if not result or not result.get("access_token"):
                raise OutlookError("Microsoft login is required")
            return result["access_token"]

    def _request(self, method: str, path: str, payload: dict | None = None,
                 event_timezone: str = "UTC") -> dict:
        url = _graph_url(path)
        if not re.fullmatch(r"[A-Za-z0-9 _+:/.-]{1,100}", event_timezone):
            raise OutlookError("Event uses an unsupported timezone")
        headers = {"Authorization": "Bearer " + self._token(), "Accept": "application/json",
                   "Prefer": 'IdType="ImmutableId", outlook.timezone="' + event_timezone + '"'}
        data = None
        if payload is not None:
            headers["Content-Type"] = "application/json"
            data = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        try:
            with self._opener.open(Request(url, data=data, headers=headers, method=method), timeout=10) as response:
                raw = response.read()
        except HTTPError as exc:
            try:
                code = json.loads(exc.read()).get("error", {}).get("code")
            except (ValueError, AttributeError):
                code = None
            raise OutlookError(f"Graph HTTP {exc.code}: {_safe_code(code)}") from None
        except (URLError, TimeoutError, OSError):
            raise OutlookError("Graph network request failed") from None
        try:
            result = json.loads(raw) if raw else {}
        except (ValueError, UnicodeDecodeError):
            raise OutlookError("Graph returned an invalid JSON response") from None
        if not isinstance(result, dict):
            raise OutlookError("Graph returned an invalid response")
        return result

    def _list(self, path: str) -> list[dict]:
        result = []
        visited = set()
        while path:
            url = _graph_url(path)
            if url in visited:
                raise OutlookError("Graph repeated a pagination link")
            visited.add(url)
            page = self._request("GET", url)
            values = page.get("value")
            if not isinstance(values, list) or any(not isinstance(item, dict) for item in values):
                raise OutlookError("Graph returned an invalid collection")
            result.extend(values)
            path = page.get("@odata.nextLink", "")
            if not isinstance(path, str):
                raise OutlookError("Graph returned an invalid pagination link")
        return result

    def list_calendars(self) -> list[dict]:
        values = self._list("/me/calendars?" + urlencode({"$select": "id,name,canEdit"}))
        try:
            return [{"id": value["id"], "name": value["name"], "canEdit": value.get("canEdit", False)}
                    for value in values]
        except KeyError:
            raise OutlookError("Graph calendar is missing required fields") from None

    def _event(self, value: dict) -> dict:
        try:
            event_id = value["id"]
            all_day = value["isAllDay"]
            if not isinstance(event_id, str) or not event_id or not isinstance(all_day, bool):
                raise OutlookError("Graph event is missing valid identity fields")
            if all_day:
                original_zone = value.get("originalStartTimeZone") or "UTC"
                if original_zone != (value.get("originalEndTimeZone") or original_zone):
                    raise OutlookError("All-day event has inconsistent timezones")
                # Ask Graph to convert Windows timezone IDs back to the original zone.
                # This preserves calendar dates even for UTC+14 source events.
                if original_zone != "UTC":
                    value = self._request("GET", "/me/calendars/" + quote(self.source_calendar, safe="")
                                          + "/events/" + quote(event_id, safe=""), event_timezone=original_zone)
                start = datetime.fromisoformat(value["start"]["dateTime"])
                end = datetime.fromisoformat(value["end"]["dateTime"])
                if start.time() != day_time() or end.time() != day_time() or end <= start:
                    raise OutlookError("All-day event has invalid calendar dates")
                normalized_start, normalized_end = start.date().isoformat(), end.date().isoformat()
            else:
                moments = []
                for field in ("start", "end"):
                    stamp = value[field]
                    parsed = datetime.fromisoformat(stamp["dateTime"])
                    if parsed.tzinfo is None:
                        if stamp["timeZone"] != "UTC":
                            raise OutlookError("Graph returned an unexpected event timezone")
                        parsed = parsed.replace(tzinfo=timezone.utc)
                    moments.append(parsed.astimezone(timezone.utc))
                if moments[1] < moments[0]:
                    raise OutlookError("Event ends before it starts")
                normalized_start, normalized_end = [moment.isoformat().replace("+00:00", "Z")
                                                    for moment in moments]
            return {"id": event_id, "title": value.get("subject") or "", "all_day": all_day,
                    "start": normalized_start, "end": normalized_end}
        except (KeyError, TypeError, ValueError):
            raise OutlookError("Graph event is missing valid time fields") from None

    def list_source_events(self) -> list[dict]:
        if not self.source_calendar:
            raise OutlookError("Select an Outlook source calendar first")
        fields = "id,subject,isAllDay,start,end,type,isCancelled,attendees,originalStartTimeZone,originalEndTimeZone"
        values = self._list("/me/calendars/" + quote(self.source_calendar, safe="")
                            + "/events?" + urlencode({"$select": fields}))
        return [self._event(value) for value in values if value.get("type") == "singleInstance"
                and not value.get("isCancelled") and not value.get("attendees")]

    def write_target_event(self, event: dict, transaction_id: str, event_id: str | None = None) -> str:
        if not self.target_calendar:
            raise OutlookError("Select an Outlook receiving calendar first")
        try:
            all_day = event["all_day"]
            if not isinstance(all_day, bool) or not isinstance(event["title"], str):
                raise ValueError
            if all_day:
                start = date.fromisoformat(event["start"])
                end = date.fromisoformat(event["end"])
                if (event["start"], event["end"]) != (start.isoformat(), end.isoformat()):
                    raise ValueError
                zone = "China Standard Time"
                times = [value.isoformat() + "T00:00:00" for value in (start, end)]
                if end <= start:
                    raise ValueError
            else:
                start, end = _moment(event["start"]), _moment(event["end"])
                if end < start:
                    raise ValueError
                zone = "UTC"
                times = [value.replace(tzinfo=None).isoformat() for value in (start, end)]
            payload = {"subject": event["title"], "isAllDay": all_day,
                       "start": {"dateTime": times[0], "timeZone": zone},
                       "end": {"dateTime": times[1], "timeZone": zone}}
        except (KeyError, TypeError, ValueError):
            raise OutlookError("Cannot write an invalid calendar event") from None
        path = "/me/calendars/" + quote(self.target_calendar, safe="") + "/events"
        if event_id:
            result = self._request("PATCH", path + "/" + quote(event_id, safe=""), payload)
        else:
            if not isinstance(transaction_id, str) or not transaction_id:
                raise OutlookError("A stable transaction ID is required")
            payload["transactionId"] = transaction_id
            result = self._request("POST", path, payload)
        result_id = result.get("id")
        if not isinstance(result_id, str) or not result_id:
            raise OutlookError("Graph write did not return an event ID")
        return result_id
