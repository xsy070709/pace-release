#include "desktop_widgets.h"

#include "agenda_grid.h"

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <windowsx.h>
#include <flutter_windows.h>
#include <iterator>
#include <map>

#include <algorithm>
#include <array>
#include <cstdint>
#include <deque>
#include <optional>
#include <string>
#include <utility>
#include <vector>

namespace {
using Value = flutter::EncodableValue;
using Map = flutter::EncodableMap;
using List = flutter::EncodableList;

const Value* Field(const Map& map, const char* key) {
  const auto found = map.find(Value(std::string(key)));
  return found == map.end() ? nullptr : &found->second;
}

template <typename T>
const T* Read(const Map& map, const char* key) {
  const auto* value = Field(map, key);
  return value ? std::get_if<T>(value) : nullptr;
}

std::optional<int64_t> Number(const Map& map, const char* key) {
  if (const auto* value = Read<int32_t>(map, key)) return *value;
  if (const auto* value = Read<int64_t>(map, key)) return *value;
  return std::nullopt;
}

std::wstring Wide(const std::string& utf8) {
  if (utf8.empty()) return {};
  const int count = MultiByteToWideChar(CP_UTF8, 0, utf8.data(),
                                        static_cast<int>(utf8.size()), nullptr, 0);
  if (count <= 0) return {};
  std::wstring output(count, L'\0');
  MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()),
                      output.data(), count);
  return output;
}

constexpr int64_t kMinutes = 1440;
constexpr int kHeader = 42;
constexpr int kRow = 32;
constexpr int kRows = 12;
constexpr int kMinWidth = 224;
constexpr int kMinHeight = 110;
constexpr int kFocusMinHeight = 148;
constexpr UINT kRefresh = 1;
constexpr UINT kReveal = 200;
constexpr UINT kTop = 201;
constexpr UINT kClose = 202;
constexpr UINT kExit = 203;
constexpr UINT kFirstRow = 300;
constexpr UINT kFirstGridCell = 400;
constexpr wchar_t kClass[] = L"PACE.DesktopWidget.v1";

int64_t CivilDay(const SYSTEMTIME& date) {
  SYSTEMTIME midnight = date;
  midnight.wHour = midnight.wMinute = midnight.wSecond = midnight.wMilliseconds = 0;
  const SYSTEMTIME epoch{2026, 11, 0, 30, 0, 0, 0, 0};
  FILETIME ticks{}, origin{};
  if (!SystemTimeToFileTime(&midnight, &ticks) || !SystemTimeToFileTime(&epoch, &origin)) return 0;
  const ULARGE_INTEGER a{{ticks.dwLowDateTime, ticks.dwHighDateTime}};
  const ULARGE_INTEGER b{{origin.dwLowDateTime, origin.dwHighDateTime}};
  return (static_cast<int64_t>(a.QuadPart) - static_cast<int64_t>(b.QuadPart)) / 864000000000LL;
}

int64_t DayOf(int64_t minute) {
  return minute / kMinutes - (minute % kMinutes < 0 ? 1 : 0);
}

std::wstring Clock(int64_t minute) {
  const auto value = static_cast<int>((minute % kMinutes + kMinutes) % kMinutes);
  wchar_t time[6]{};
  swprintf_s(time, L"%02d:%02d", value / 60, value % 60);
  return time;
}

std::wstring Updated(int64_t millis) {
  if (millis <= 0 || millis > 253402300799999LL) return {};
  ULARGE_INTEGER ticks{};
  ticks.QuadPart = (millis + 11644473600000LL) * 10000;
  const FILETIME utc{ticks.LowPart, ticks.HighPart};
  SYSTEMTIME time{}, local{};
  if (!FileTimeToSystemTime(&utc, &time) ||
      !SystemTimeToTzSpecificLocalTime(nullptr, &time, &local)) return {};
  return L"更新 " + std::to_wstring(local.wMonth) + L"/" +
      std::to_wstring(local.wDay) + L" " + Clock(local.wHour * 60 + local.wMinute);
}

struct Row {
  int64_t id;
  std::wstring title;
  int64_t start = 0;
  int64_t end = 0;
  bool all_day = false;
  std::optional<int64_t> due;
};

UINT DpiFor(HWND window) {
  return std::max(96u, FlutterDesktopGetDpiForMonitor(
      MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST)));
}

struct Snapshot {
  std::string scope;
  int64_t first_day = 0;
  int64_t last_day = -1;
  int64_t updated = 0;
  std::vector<Row> agenda;
  std::vector<Row> agenda_previous;
  int64_t agenda_grid_first = 0;
  std::vector<Row> tasks;
  std::vector<Row> countdowns;
  std::string theme;
  bool follow_system = true;
  int64_t task_count = 0;
  int64_t deadline_count = 0;
  int64_t countdown_count = 0;
  std::optional<int64_t> completed_count;
  std::map<int64_t, int64_t> day_counts;
};

std::vector<Row> DecodeRows(const Map& data, const char* field, bool agenda) {
  const auto* list = Read<List>(data, field);
  std::vector<Row> rows;
  if (!list || list->size() > 192) return rows;
  for (const auto& entry : *list) {
    const auto* map = std::get_if<Map>(&entry);
    if (!map) continue;
    const auto id = Number(*map, "id");
    const auto* title = Read<std::string>(*map, "title");
    if (!id || *id <= 0 || !title || title->empty() || title->size() > 640) continue;
    Row row{*id, Wide(*title), 0, 0, false, std::nullopt};
    if (agenda) {
      const auto start = Number(*map, "start");
      const auto end = Number(*map, "end");
      if (!start || !end || *end <= *start) continue;
      row.start = *start;
      row.end = *end;
      if (const auto* all = Read<bool>(*map, "allDay")) row.all_day = *all;
    } else if (std::string(field) == "countdowns") {
      const auto day = Number(*map, "day");
      if (!day) continue;
      row.due = *day * kMinutes;
    } else {
      row.due = Number(*map, "due");
    }
    rows.push_back(std::move(row));
  }
  return rows;
}

std::optional<Snapshot> Decode(const Map& data) {
  const auto* scope = Read<std::string>(data, "scope");
  const auto first = Number(data, "firstDay"), last = Number(data, "lastDay");
  const auto updated = Number(data, "updatedAt");
  if (Number(data, "version") != 1 || !scope || scope->size() != 64 ||
      !first || !last || *last < *first || !updated) return std::nullopt;
  auto agenda = DecodeRows(data, "agenda", true);
  const auto grid_first = Number(data, "agendaGridFirstDay") == *first - 1 ?
      *first - 1 : *first;
  auto previous = grid_first < *first ? DecodeRows(data, "agendaPrevious", true) :
      std::vector<Row>{};
  // The preceding date uses its own bounded cache so it cannot displace the list.
  if (previous.size() > 48) previous.clear();
  auto tasks = DecodeRows(data, "tasks", false);
  auto countdowns = DecodeRows(data, "countdowns", false);
  const auto* theme = Read<std::string>(data, "theme");
  const auto* follow_system = Read<bool>(data, "followSystem");
  const auto deadlines = std::count_if(tasks.begin(), tasks.end(),
      [](const Row& row) { return row.due.has_value(); });
  const auto task_count = Number(data, "taskCount").value_or(tasks.size());
  const auto deadline_count = Number(data, "deadlineCount").value_or(deadlines);
  const auto countdown_count = Number(data, "countdownCount").value_or(countdowns.size());
  std::map<int64_t, int64_t> day_counts;
  if (const auto* counts = Read<Map>(data, "dayCounts")) {
    for (int i = -1; i < 8; ++i) {
      const auto key = std::to_string(*first + i);
      auto count = Number(*counts, key.c_str());
      if (count && *count >= 0) day_counts.emplace(*first + i, *count);
    }
  }
  const auto completed = Number(data, "completedTaskCount");
  return Snapshot{*scope, *first, *last, *updated, std::move(agenda),
                  std::move(previous), grid_first, std::move(tasks),
                  std::move(countdowns), theme ? *theme : "",
                  follow_system ? *follow_system : true, task_count,
                  deadline_count, countdown_count, completed, std::move(day_counts)};
}

bool DarkMode() {
  HIGHCONTRASTW contrast{sizeof(contrast), 0, nullptr};
  if (SystemParametersInfoW(SPI_GETHIGHCONTRAST, sizeof(contrast), &contrast, 0) &&
      (contrast.dwFlags & HCF_HIGHCONTRASTON)) return false;
  DWORD value = 1, size = sizeof(value);
  RegGetValueW(HKEY_CURRENT_USER, L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
               L"AppsUseLightTheme", RRF_RT_REG_DWORD, nullptr, &value, &size);
  return value == 0;
}

bool HighContrast() {
  HIGHCONTRASTW contrast{sizeof(contrast), 0, nullptr};
  return SystemParametersInfoW(SPI_GETHIGHCONTRAST, sizeof(contrast), &contrast, 0) &&
      (contrast.dwFlags & HCF_HIGHCONTRASTON);
}

std::wstring AgendaLabel(const Row& row, int64_t day, int64_t now) {
  const auto event_day = std::max(day, DayOf(row.start));
  const auto ahead = event_day - day;
  const auto date = ahead > 0 ? std::to_wstring(ahead) + L"天后 " : L"";
  if (row.all_day) return date + L"全天  ";
  const auto start = row.start < day * kMinutes ? L"延续" : Clock(row.start);
  const auto end = row.end >= (event_day + 1) * kMinutes ? L"跨日" : Clock(row.end);
  const auto state = row.end <= now ? L"已结束" : row.start <= now ? L"进行中" : L"待开始";
  return date + start + L"–" + end + L" " + state + L"  ";
}

std::wstring TaskLabel(const Row& row, int64_t day, int64_t now) {
  if (!row.due) return {};
  const auto remaining = DayOf(*row.due) - day;
  if (remaining == 0) return *row.due < now ? L"今日已逾期  " : L"今天  ";
  if (remaining < 0) return L"逾期" + std::to_wstring(-remaining) + L"天  ";
  return std::to_wstring(remaining) + L"天后  ";
}

enum class Urgency { none, overdue, today, soon, week, later };

Urgency DueUrgency(const Row& row, int64_t day, int64_t now, bool countdown) {
  if (!row.due) return Urgency::none;
  const auto remaining = DayOf(*row.due) - day;
  if (remaining < 0 || (!countdown && *row.due < now)) return Urgency::overdue;
  if (remaining == 0) return Urgency::today;
  if (remaining <= 2) return Urgency::soon;
  if (remaining <= 7) return Urgency::week;
  return Urgency::later;
}

std::wstring CountdownLabel(const Row& row, int64_t day) {
  const auto remaining = DayOf(*row.due) - day;
  if (remaining < 0) return L"已过 " + std::to_wstring(-remaining) + L" 天  ";
  if (remaining == 0) return L"就是今天  ";
  return std::to_wstring(remaining) + L" 天后  ";
}

std::optional<SYSTEMTIME> CivilDateParts(int64_t day) {
  const SYSTEMTIME epoch{2026, 11, 0, 30, 0, 0, 0, 0};
  FILETIME origin{};
  if (!SystemTimeToFileTime(&epoch, &origin)) return {};
  ULARGE_INTEGER ticks{{origin.dwLowDateTime, origin.dwHighDateTime}};
  const auto offset = day * 864000000000LL;
  if (offset < 0 && static_cast<uint64_t>(-offset) > ticks.QuadPart) return {};
  ticks.QuadPart += offset;
  const FILETIME value{ticks.LowPart, ticks.HighPart};
  SYSTEMTIME date{};
  if (!FileTimeToSystemTime(&value, &date)) return {};
  return date;
}

std::wstring CivilDate(int64_t day) {
  const auto date = CivilDateParts(day);
  return date ? std::to_wstring(date->wMonth) + L"/" + std::to_wstring(date->wDay) + L"  " : L"";
}

std::wstring GridWeekday(int64_t day) {
  const auto date = CivilDateParts(day);
  constexpr const wchar_t* names[] = {L"周日", L"周一", L"周二", L"周三", L"周四", L"周五", L"周六"};
  return date ? names[date->wDayOfWeek] : L"";
}

// Each placement is expressed in screen pixels, with client size in DIPs.
RECT Fit(RECT desired) {
  const auto monitor = MonitorFromRect(&desired, MONITOR_DEFAULTTONEAREST);
  MONITORINFO info{sizeof(info), {}, {}, 0};
  if (!GetMonitorInfoW(monitor, &info)) return desired;
  const RECT bounds = info.rcWork;
  const LONG width = std::min(desired.right - desired.left, bounds.right - bounds.left);
  const LONG height = std::min(desired.bottom - desired.top, bounds.bottom - bounds.top);
  const LONG x = std::clamp(desired.left, bounds.left, bounds.right - width);
  const LONG y = std::clamp(desired.top, bounds.top, bounds.bottom - height);
  return {x, y, x + width, y + height};
}
}  // namespace

class DesktopWidgets::State {
 public:
  struct Note {
    Note(State* owner, std::string kind, int index)
        : owner(owner), kind(std::move(kind)), index(index), section(Wide(this->kind)) {
      if (index > 0) section += L"." + std::to_wstring(index);
    }

    State* owner;
    std::string kind;
    int index;
    std::wstring section;
    HWND window = nullptr;
    bool top = false;
    std::array<HWND, kRows> row_buttons{};
    std::array<std::optional<int64_t>, kRows> links{};
    std::array<std::wstring, kRows> prefixes{};
    std::array<std::wstring, kRows> titles{};
    std::array<std::wstring, kRows> dates{};
    std::wstring hero_number, hero_status;
    bool IsFocus() const { return true; }
    bool IsDateFocus() const { return kind == "deadlines" || kind == "countdowns"; }
    bool week_strip = false;
    int progress = -1;
    int64_t rendered_day = 0;
    HWND header = nullptr, pin = nullptr, close = nullptr;
    HFONT font = nullptr, title_font = nullptr, hero_font = nullptr, clock_font = nullptr;
    std::array<Urgency, kRows> urgency{};
    std::wstring footer;
    std::wstring empty;
    bool dark = false;
    int slots = 0;
    HFONT grid_small_font = nullptr;

    struct GridCell {
      int64_t id;
      RECT bounds;
      std::wstring title, time;
      bool timed;

      bool operator==(const GridCell& other) const {
        return id == other.id && EqualRect(&bounds, &other.bounds) &&
               title == other.title && time == other.time && timed == other.timed;
      }
    };

    struct GridState {
      agenda_grid::Projection projection{};
      std::vector<GridCell> cells;
      std::vector<HWND> buttons;
      RECT track{};
      int date_top = 0, band_top = 0;
      int64_t today = 0;
      int now = 0;
      bool focus = false, show_band = false;
      std::optional<int> start_hour;
    } grid;

    bool IsGrid() const { return kind == "agenda-grid"; }

    const char* Kind() const { return kind.c_str(); }
    const wchar_t* Section() const { return section.c_str(); }
    const wchar_t* Title() const {
      if (IsGrid()) return L"日程视图";
      if (kind == "agenda") return L"日程";
      if (kind == "deadlines") return L"截止日期";
      if (kind == "countdowns") return L"倒数日";
      return L"待办清单";
    }
    int Scale(int value) const { return MulDiv(value, DpiFor(window), 96); }

    void LoadFont() {
      if (font) DeleteObject(font);
      if (title_font) DeleteObject(title_font);
      if (hero_font) DeleteObject(hero_font);
      if (clock_font) DeleteObject(clock_font);
      if (grid_small_font) DeleteObject(grid_small_font);
      if (IsGrid()) {
        grid_small_font = CreateFontW(-Scale(12), 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
                                     DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
                                     CLEARTYPE_QUALITY, DEFAULT_PITCH | FF_SWISS,
                                     L"Microsoft YaHei UI");
      }
      clock_font = CreateFontW(-Scale(30), 0, 0, 0, FW_SEMIBOLD, FALSE, FALSE, FALSE,
                               DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
                               CLEARTYPE_QUALITY, DEFAULT_PITCH | FF_SWISS, L"Segoe UI");
      hero_font = CreateFontW(-Scale(39), 0, 0, 0, FW_SEMIBOLD, FALSE, FALSE, FALSE,
                              DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
                              CLEARTYPE_QUALITY, DEFAULT_PITCH | FF_SWISS, L"Segoe UI");
      title_font = CreateFontW(-Scale(15), 0, 0, 0, FW_SEMIBOLD, FALSE, FALSE, FALSE,
                               DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
                               CLEARTYPE_QUALITY, DEFAULT_PITCH | FF_SWISS, L"Microsoft YaHei UI");
      font = CreateFontW(-Scale(14), 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE, DEFAULT_CHARSET,
                         OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY,
                         DEFAULT_PITCH | FF_SWISS, L"Microsoft YaHei UI");
    }

    HWND Button(UINT id, LPCWSTR text) {
      return CreateWindowExW(0, L"BUTTON", text,
          WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_OWNERDRAW, 0, 0, 0, 0, window,
          reinterpret_cast<HMENU>(static_cast<UINT_PTR>(id)), GetModuleHandleW(nullptr), nullptr);
    }

    void CreateChildren() {
      LoadFont();
      header = Button(kReveal, Title());
      pin = Button(kTop, L"置顶");
      close = Button(kClose, L"关闭");
      if (!IsGrid()) {
        for (size_t i = 0; i < row_buttons.size(); ++i)
          row_buttons[i] = Button(kFirstRow + static_cast<UINT>(i), L"");
      }
      SetTimer(window, kRefresh, 30 * 1000, nullptr);
    }

    void Layout() {
      RECT client{};
      GetClientRect(window, &client);
      const int margin = Scale(8), control = Scale(46);
      const int header_height = Scale(kHeader);
      const int row_height = std::max(1, Scale(kRow));
      const int width = static_cast<int>(client.right);
      const int height = static_cast<int>(client.bottom);
      MoveWindow(header, margin, margin, std::max(1, width - margin * 3 - control * 2),
                 header_height - margin * 2, TRUE);
      MoveWindow(pin, width - margin - control * 2, margin, control, header_height - margin * 2, TRUE);
      MoveWindow(close, width - margin - control, margin, control, header_height - margin * 2, TRUE);
      if (IsGrid()) {
        Refresh();
        return;
      }
      week_strip = kind == "agenda" && width >= Scale(260) && height >= Scale(255);
      const int row_top = header_height + (week_strip ? Scale(35) : 0);
      const int focus_height = Scale(68);
      const int tail_height = Scale(42);
      if (IsFocus()) {
        slots = std::clamp(1 + (height - row_top - focus_height - Scale(24)) / tail_height, 1, kRows);
        for (int i = 0; i < slots; ++i)
          MoveWindow(row_buttons[i], margin,
                     row_top + (i == 0 ? 0 : focus_height + (i - 1) * tail_height),
                     std::max(1, width - 2 * margin),
                     i == 0 ? std::max(Scale(38), std::min(focus_height, height-row_top-Scale(24))) : tail_height-1, TRUE);
      } else {
        slots = std::clamp((height - header_height - Scale(24)) / row_height, 1, kRows);
        for (int i = 0; i < slots; ++i)
          MoveWindow(row_buttons[i], margin, header_height + i * row_height,
                     std::max(1, width - 2 * margin), row_height - 1, TRUE);
      }
      Refresh();
    }

    void Refresh() {
      const auto& theme = owner->snapshot ? owner->snapshot->theme : std::string();
      const bool follows_system = !owner->snapshot || owner->snapshot->follow_system;
      dark = !HighContrast() && (theme == "dark" || (follows_system && DarkMode()));
      std::vector<const Row*> rows;
      const auto& data = owner->snapshot;
      SYSTEMTIME local{};
      GetLocalTime(&local);
      const auto day = CivilDay(local);
      const int minute = local.wHour * 60 + local.wMinute;
      if (IsGrid()) {
        RefreshGrid(day, minute);
        return;
      }
      rendered_day = day;
      progress = -1;
      const int64_t now = day * kMinutes + minute;
      const bool covered = data && day >= data->first_day && day <= data->last_day;
      if (kind == "agenda" && covered) {
        for (const auto& row : data->agenda)
          if (row.end > now) rows.push_back(&row);
        const auto hero = std::find_if(rows.begin(), rows.end(), [day](const Row* row) {
          return !row->all_day && row->start < (day + 1) * kMinutes;
        });
        if (hero != rows.end()) std::rotate(rows.begin(), hero, hero + 1);
      } else if (data && kind == "countdowns") {
        for (const auto& row : data->countdowns) rows.push_back(&row);
        std::sort(rows.begin(), rows.end(), [day](const Row* left, const Row* right) {
          const auto a = DayOf(*left->due), b = DayOf(*right->due);
          if ((a >= day) != (b >= day)) return a >= day;
          if (a != b) return a >= day ? a < b : a > b;
          return left->id < right->id;
        });
      } else if (data && kind != "agenda") {
        for (const auto& row : data->tasks) {
          if (kind != "deadlines" || row.due) rows.push_back(&row);
        }
      }

      footer = data ? Updated(data->updated) : L"";
      if (data && (IsFocus() || slots <= 2) && kind != "agenda") {
        const auto count = kind == "tasks" ? data->task_count :
            kind == "deadlines" ? data->deadline_count : data->countdown_count;
        footer = std::to_wstring(count) + (kind == "countdowns" ? L" 个 · " : L" 项 · ") + footer;
      }
      if (data && kind == "tasks" && data->completed_count && *data->completed_count >= 0 &&
          data->task_count >= 0 && data->task_count <= INT32_MAX &&
          *data->completed_count <= INT32_MAX) {
        const auto total = data->task_count + *data->completed_count;
        if (total > 0) {
          progress = static_cast<int>(*data->completed_count * 100 / total);
          footer = L"全部任务 " + std::to_wstring(*data->completed_count) + L"/" +
              std::to_wstring(total) + L" 已完成";
        }
      }
      empty = !data ? L"打开步调以载入内容" : kind == "tasks" ? L"没有未完成任务"
          : kind == "deadlines" ? L"没有任务截止日期"
          : kind == "countdowns" ? L"还没有倒数日"
          : covered ? L"今天没有日程" : L"打开步调以更新日程";
      for (int i = 0; i < kRows; ++i) {
        const auto next_id = i < slots && static_cast<size_t>(i) < rows.size()
            ? std::optional<int64_t>(rows[i]->id) : std::nullopt;
        if (links[i] != next_id) CancelButton(row_buttons[i]);
        links[i] = next_id;
        if (i < slots && static_cast<size_t>(i) < rows.size()) {
          const auto& row = *rows[i];
          urgency[i] = kind == "agenda" ? Urgency::none :
              DueUrgency(row, day, now, kind == "countdowns");
          const auto prefix = kind == "agenda" ? AgendaLabel(row, day, now) :
              kind == "countdowns" ? CountdownLabel(row, day) : TaskLabel(row, day, now);
          const auto date = IsDateFocus() && row.due ?
              CivilDate(DayOf(*row.due)) + (kind == "deadlines" ? Clock(*row.due) : L"") : L"";
          const auto label = prefix + date + row.title;
          prefixes[i] = prefix;
          titles[i] = row.title;
          dates[i] = date;
          if (kind == "agenda") {
            dates[i] = prefix;
            prefixes[i] = L"";
            if (i == 0) {
              hero_number = row.all_day ? L"全天" : row.start < day * kMinutes ? L"跨日" : Clock(row.start);
              hero_status = row.start >= (day + 1) * kMinutes ?
                  CivilDate(DayOf(row.start)) : L"今日安排";
            }
          } else if (kind == "tasks") {
            dates[i] = prefix;
            prefixes[i] = L"";
            if (i == 0) {
              hero_number = std::to_wstring(data->task_count);
              hero_status = L"项待办";
            }
          }
          if (IsDateFocus() && row.due) {
            const auto remaining = DayOf(*row.due) - day;
            if (kind == "countdowns") urgency[i] = remaining < 0 ? Urgency::none : Urgency::week;
            if (i == 0) {
              hero_number = std::to_wstring(remaining < 0 ? -remaining : remaining);
              hero_status = kind == "countdowns" ?
                  (remaining < 0 ? L"已过去" : remaining == 0 ? L"就在今天" : L"还有") :
                  (*row.due < now ? L"已逾期" : remaining == 0 ? L"今天截止" : L"剩余");
            }
          }
          SetWindowTextW(row_buttons[i], label.c_str());
          ShowWindow(row_buttons[i], SW_SHOWNA);
        } else {
          SetWindowTextW(row_buttons[i], L"");
          ShowWindow(row_buttons[i], SW_HIDE);
        }
      }
      if (!rows.empty()) empty.clear();
      SetWindowTextW(pin, top ? L"取消置顶" : L"置顶");
      RedrawWindow(window, nullptr, nullptr, RDW_INVALIDATE | RDW_ALLCHILDREN);
    }

    void RefreshGrid(int64_t today, int now) {
      RECT client{};
      GetClientRect(window, &client);
      const int width = client.right;
      const int height = client.bottom;
      const bool focus = height < Scale(240);
      const int days = focus ? 1 : width >= Scale(640) && height >= Scale(355) ? 7 :
          width >= Scale(430) ? 3 : width >= Scale(310) ? 2 : 1;
      if (today != grid.today) grid.start_hour.reset();
      const int band_size = Scale(23);
      const int band_lanes = height >= Scale(380) ? 2 : 1;
      const int date_top = Scale(kHeader + 2);
      const int band_top = date_top + Scale(38);
      const int bottom = height - Scale(29);
      const int left = Scale(56);
      const int right = width - Scale(12);
      const auto boundary = [&](int column) { return left + (right - left) * column / days; };
      const auto& data = owner->snapshot;
      std::vector<agenda_grid::Event> events;
      std::map<int64_t, const Row*> records;
      if (data) {
        const auto add = [&](const std::vector<Row>& rows) {
          for (const auto& row : rows) {
            if (!records.emplace(row.id, &row).second) continue;
            events.push_back({row.id, row.start, row.end, row.all_day});
          }
        };
        add(data->agenda);
        add(data->agenda_previous);
      }
      const auto first = data ? data->agenda_grid_first : 1;
      const auto last = data ? data->last_day : 0;
      const std::map<int64_t, int64_t> no_counts;
      const auto& counts = data ? data->day_counts : no_counts;
      const int axis_reserve = (band_lanes * band_size) + Scale(12);
      const int hours = std::clamp((bottom - band_top - axis_reserve) / Scale(32), 4, 24);
      auto projection = agenda_grid::Project(std::move(events), today, now, days,
          hours, band_lanes, std::max(1, (right - left) / days / Scale(25)),
          focus, first, last, counts, grid.start_hour);
      int visible_band = 0;
      for (const auto& block : projection.banner)
        visible_band = std::max(visible_band, block.lane + 1);
      const int plot_top = band_top + visible_band * band_size + Scale(11);
      std::vector<GridCell> cells;
      const auto add_cell = [&](int64_t id, const RECT& bounds, std::wstring text,
                                std::wstring time, bool timed) {
        if (bounds.right > bounds.left && bounds.bottom > bounds.top) {
          cells.push_back({id, bounds, std::move(text), std::move(time), timed});
        }
      };

      if (projection.focus) {
        const auto& row = *records.at(*projection.focus);
        const auto time = row.all_day ? L"全天" :
            DayOf(row.start) != DayOf(row.end - 1) ?
                L"跨天 · " + CivilDate(DayOf(row.start)) + Clock(row.start) + L"–" + Clock(row.end) :
                Clock(row.start) + L"–" + Clock(row.end);
        add_cell(row.id, {Scale(12), band_top + Scale(4), right, bottom}, row.title, time, false);
      } else {
        for (const auto& block : projection.banner) {
          const int y = band_top + band_size * block.lane;
          const auto& row = *records.at(block.id);
          add_cell(row.id, {boundary(block.column) + Scale(2), y,
                           boundary(block.column + block.columns) - Scale(2),
                           y + band_size - Scale(2)},
                   (block.overnight ? L"跨天 · " : L"") + row.title, L"", false);
        }
        const auto position = [&](int minute) {
          return plot_top + MulDiv(minute - projection.start, bottom - plot_top,
                              projection.stop - projection.start);
        };
        for (const auto& block : projection.timed) {
          const int x = boundary(block.column);
          const int col_width = boundary(block.column + 1) - x;
          const int from = position(block.start), until = std::max(from + 1, position(block.end));
          const auto& row = *records.at(block.id);
          add_cell(row.id, {x + col_width * block.lane / block.lanes + Scale(2), from,
                           x + col_width * (block.lane + 1) / block.lanes - Scale(2), until},
                   row.title, Clock(row.start) + L"–" + Clock(row.end), true);
        }
      }
      grid.today = today;
      grid.now = now;
      grid.projection = std::move(projection);
      grid.track = {left, plot_top, right, bottom};
      grid.date_top = date_top;
      grid.band_top = band_top;
      grid.show_band = visible_band > 0;
      grid.focus = focus;
      auto previous = std::exchange(grid.cells, std::move(cells));
      for (size_t i = 0; i < grid.cells.size(); ++i) {
        if (i == grid.buttons.size()) {
          grid.buttons.push_back(Button(kFirstGridCell + static_cast<UINT>(i), L""));
        }
        const auto& cell = grid.cells[i];
        const bool changed = i >= previous.size() || !(previous[i] == cell);
        if (!changed) continue;
        const auto button = grid.buttons[i];
        CancelButton(button);
        auto label = cell.title + (cell.time.empty() ? L"" : L" · " + cell.time);
        SetWindowTextW(button, label.c_str());
        const auto& r = cell.bounds;
        MoveWindow(button, r.left, r.top, r.right - r.left, r.bottom - r.top, FALSE);
        ShowWindow(button, SW_SHOWNA);
      }
      for (size_t i = grid.cells.size(); i < previous.size(); ++i) {
        CancelButton(grid.buttons[i]);
        ShowWindow(grid.buttons[i], SW_HIDE);
      }
      SetWindowTextW(pin, top ? L"取消置顶" : L"置顶");
      RedrawWindow(window, nullptr, nullptr, RDW_INVALIDATE | RDW_ALLCHILDREN);
    }

    struct GridColors {
      COLORREF paper, ink, muted, accent, tint, today, rule;
      COLORREF event, band, event_ink, now, now_halo;
    };

    GridColors GridTheme() const {
      if (HighContrast()) {
        const auto paper = GetSysColor(COLOR_WINDOW);
        const auto ink = GetSysColor(COLOR_WINDOWTEXT);
        const auto highlight = GetSysColor(COLOR_HIGHLIGHT);
        const auto highlight_ink = GetSysColor(COLOR_HIGHLIGHTTEXT);
        return {paper, ink, ink, ink, paper, paper, ink,
                highlight, highlight, highlight_ink, ink, paper};
      }
      const auto theme = owner->snapshot ? owner->snapshot->theme : "";
      if (dark) return {RGB(32, 43, 60), RGB(236, 244, 244), RGB(182, 201, 206), RGB(179, 224, 255), RGB(67, 93, 128), RGB(52, 73, 100),
              RGB(81, 100, 120), RGB(121, 184, 239), RGB(177, 162, 238), RGB(24, 36, 53), RGB(255, 155, 155), RGB(24, 36, 53)};
      if (theme == "warm") return {RGB(255, 244, 232), RGB(73, 46, 36), RGB(115, 81, 61), RGB(150, 63, 34), RGB(244, 211, 184), RGB(252, 226, 204),
              RGB(213, 187, 166), RGB(163, 79, 46), RGB(128, 97, 31), RGB(255, 255, 255), RGB(185, 44, 76), RGB(255, 255, 255)};
      if (theme == "green") return {RGB(235, 245, 237), RGB(28, 66, 55), RGB(67, 94, 82), RGB(32, 92, 67), RGB(191, 224, 201), RGB(212, 235, 217),
              RGB(170, 203, 181), RGB(38, 117, 84), RGB(61, 104, 124), RGB(255, 255, 255), RGB(185, 44, 76), RGB(255, 255, 255)};
      return {RGB(237, 244, 255), RGB(29, 55, 67), RGB(64, 91, 103), RGB(24, 78, 128), RGB(195, 220, 255), RGB(220, 235, 255),
              RGB(187, 205, 227), RGB(40, 104, 168), RGB(103, 86, 166), RGB(255, 255, 255), RGB(185, 44, 76), RGB(255, 255, 255)};
    }

    static void Solid(HDC dc, const RECT& bounds, COLORREF color) {
      if (bounds.right <= bounds.left || bounds.bottom <= bounds.top) return;
      const auto brush = CreateSolidBrush(color);
      FillRect(dc, &bounds, brush);
      DeleteObject(brush);
    }

    void Rounded(HDC dc, const RECT& bounds, COLORREF color) const {
      const auto brush = CreateSolidBrush(color);
      const auto old_brush = SelectObject(dc, brush);
      const auto old_pen = SelectObject(dc, GetStockObject(NULL_PEN));
      RoundRect(dc, bounds.left, bounds.top, bounds.right, bounds.bottom, Scale(8), Scale(8));
      SelectObject(dc, old_pen);
      SelectObject(dc, old_brush);
      DeleteObject(brush);
    }

    int GridNowY() const {
      const auto& p = grid.projection;
      if (grid.now < p.start || grid.now >= p.stop || p.stop <= p.start) return -1;
      return grid.track.top + MulDiv(grid.now - p.start, grid.track.bottom - grid.track.top,
                                   p.stop - p.start);
    }

    void PaintGridCell(const DRAWITEMSTRUCT& draw) const {
      const auto i = draw.CtlID - kFirstGridCell;
      const auto colors = GridTheme();
      const RECT rect = draw.rcItem;
      Solid(draw.hDC, rect, colors.paper);
      if (i >= grid.cells.size()) return;
      const auto& cell = grid.cells[i];
      const bool pushed = (draw.itemState & ODS_SELECTED) && !HighContrast();
      Rounded(draw.hDC, rect, pushed ? colors.accent : (cell.timed ? colors.event : colors.band));
      Solid(draw.hDC, {rect.left, rect.top, rect.left + Scale(2), rect.bottom},
            pushed ? colors.event_ink : (cell.timed ? colors.event : colors.band));
      if (cell.timed) {
        const auto& p = grid.projection;
        const auto col = static_cast<int>(grid.today - p.first_day);
        const auto today_left = grid.track.left + (grid.track.right - grid.track.left) * col / p.days;
        const auto today_right = grid.track.left + (grid.track.right - grid.track.left) * (col + 1) / p.days;
        const auto line = GridNowY() - cell.bounds.top;
        if (cell.bounds.left >= today_left && cell.bounds.right <= today_right &&
            line >= 0 && line < rect.bottom) {
          Solid(draw.hDC, {rect.left, line - Scale(1), rect.right, line + Scale(3)}, colors.now_halo);
          Solid(draw.hDC, {rect.left, line, rect.right, line + Scale(2)}, colors.now);
        }
      }
      RECT label{rect.left + Scale(6), rect.top, rect.right - Scale(3), rect.bottom};
      const auto height = rect.bottom - rect.top;
      if (height >= Scale(16)) {
        const auto width = rect.right - rect.left;
        const bool details = !cell.time.empty() && height >= Scale(33) && width >= Scale(68);
        const bool narrow_times = cell.timed && width >= Scale(36) && height >= Scale(49) && !details;
        const auto ink = colors.event_ink;
        const auto muted = colors.event_ink;
        if (details || narrow_times) {
          label.bottom = rect.top + (grid.focus ? height / 2 : Scale(17));
          const RECT subline{label.left, label.bottom, label.right,
                             grid.focus ? rect.bottom : std::min(rect.bottom, label.bottom + Scale(16))};
          if (narrow_times) {
            const auto dash = cell.time.find(L'–');
            Label(draw.hDC, subline, cell.time.substr(0, dash), muted, grid_small_font);
            Label(draw.hDC, {subline.left, subline.bottom, subline.right,
                             std::min(rect.bottom, subline.bottom + Scale(16))},
                  cell.time.substr(dash + 1), muted, grid_small_font);
          } else {
            Label(draw.hDC, subline, cell.time, muted, grid_small_font);
          }
        }
        Label(draw.hDC, label, cell.title, ink, grid.focus ? title_font : grid_small_font);
      }
      if (draw.itemState & ODS_FOCUS) DrawFocusRect(draw.hDC, &rect);
    }

    void PaintGrid(HDC dc, const RECT& client) const {
      const auto colors = GridTheme();
      const auto& p = grid.projection;
      const auto& track = grid.track;
      const int days = p.days;
      if (days == 0) return;
      const auto boundary = [&](int col) { return track.left + (track.right - track.left) * col / days; };
      const auto date_left = grid.focus ? Scale(12) : track.left;
      if (!grid.focus && track.bottom > track.top) {
        for (int col = 0; col < days; ++col) {
          const auto start = boundary(col), stop = boundary(col + 1);
          const auto date = p.first_day + col;
          if (date == grid.today) {
            Rounded(dc, {start + Scale(2), grid.date_top, stop - Scale(2), grid.band_top - Scale(4)},
                    colors.tint);
            Solid(dc, {start, track.top, stop, track.bottom}, colors.today);
          } else if (!p.covered[col]) {
            Solid(dc, {start, track.top, stop, track.bottom}, colors.today);
          }
          Solid(dc, {start, track.top, start + 1, track.bottom}, colors.rule);
        }
        Solid(dc, {track.right - 1, track.top, track.right, track.bottom}, colors.rule);
        const int hour_stride = (track.bottom - track.top) / ((p.stop - p.start) / 60) < Scale(26) ? 120 : 60;
        for (int minute = p.start; minute <= p.stop; minute += hour_stride) {
          const auto y = track.top + MulDiv(minute - p.start, track.bottom - track.top, p.stop - p.start);
          Solid(dc, {track.left, y, track.right, y + 1}, colors.rule);
          Label(dc, {Scale(12), y - Scale(7), track.left - Scale(3), y + Scale(9)},
                minute == agenda_grid::kDayMinutes ? L"24:00" : Clock(minute),
                colors.muted, grid_small_font);
        }
        const auto now_y = GridNowY();
        const int today_col = static_cast<int>(grid.today - p.first_day);
        if (now_y >= track.top) {
          const int x = boundary(today_col);
          Solid(dc, {x, now_y - Scale(1), boundary(today_col + 1), now_y + Scale(3)}, colors.now_halo);
          Solid(dc, {x, now_y, boundary(today_col + 1), now_y + Scale(2)}, colors.now);
          Rounded(dc, {x - Scale(2), now_y - Scale(2), x + Scale(4), now_y + Scale(4)}, colors.now);
        }
        if (grid.show_band) {
          Label(dc, {Scale(12), grid.band_top, track.left, grid.band_top + Scale(12)},
                L"全天", colors.muted, grid_small_font);
          Label(dc, {Scale(12), grid.band_top + Scale(12), track.left, grid.band_top + Scale(24)},
                L"跨天", colors.muted, grid_small_font);
        }
      }
      for (int col = 0; col < days; ++col) {
        const auto date = p.first_day + col;
        const int x = (grid.focus ? date_left : boundary(col)) + Scale(grid.focus ? 0 : 6);
        const int right = grid.focus ? client.right - Scale(12) : boundary(col + 1) - Scale(3);
        const bool today = date == grid.today;
        const auto date_label = (today ? L"今天  " : L"") + CivilDate(date);
        const auto secondary = !p.covered[col] ? L"未缓存" :
            today ? L"现在 " + Clock(grid.now) : GridWeekday(date);
        Label(dc, {x, grid.date_top, right, grid.date_top + Scale(18)}, date_label,
              today ? colors.accent : colors.ink, grid_small_font);
        Label(dc, {x, grid.date_top + Scale(17), right, grid.date_top + Scale(32)},
              secondary, colors.muted, grid_small_font);
      }
      if (grid.cells.empty() && p.omitted == 0) {
        const auto some_covered = std::find(p.covered.begin(), p.covered.end(), true) != p.covered.end();
        const auto text = some_covered ? (days == 1 ? L"今天没有日程" : L"当前日期没有日程") :
            owner->snapshot ? L"打开步调以更新日程" : L"打开步调以载入日程";
        const int y = grid.focus ? grid.band_top : track.top + (track.bottom - track.top) / 2 - Scale(10);
        const auto x = grid.focus ? Scale(12) : track.left + Scale(12);
        const RECT empty_area{x, y, client.right - Scale(14), y + Scale(22)};
        Rounded(dc, empty_area, colors.paper);
        Label(dc, {empty_area.left + Scale(3), empty_area.top, empty_area.right, empty_area.bottom},
              text, colors.muted, grid_small_font);
      }
      if (p.omitted > 0) {
        const auto omitted = (p.at_least ? L"至少还有 " : L"还有 ") +
            std::to_wstring(p.omitted) + L" 项未显示" +
            (grid.focus ? L"" : L" · 滚轮调整时段");
        Label(dc, {Scale(12), client.bottom - Scale(22), client.right - Scale(10),
                   client.bottom - Scale(4)}, omitted, colors.muted, grid_small_font);
      } else if (!grid.focus && owner->snapshot) {
        Label(dc, {Scale(12), client.bottom - Scale(22), client.right - Scale(10),
                   client.bottom - Scale(4)}, L"滚轮调整时段", colors.muted, grid_small_font);
      }
    }


    COLORREF Paper() const {
      if (IsGrid()) return GridTheme().paper;
      if (HighContrast()) return GetSysColor(COLOR_WINDOW);
      if (dark) return RGB(28, 35, 44);
      const auto theme = owner->snapshot ? owner->snapshot->theme : "";
      if (theme == "warm") return RGB(253, 249, 243);
      if (theme == "green") return RGB(244, 250, 245);
      if (theme == "cool") return RGB(245, 249, 253);
      return GetSysColor(COLOR_WINDOW);
    }
    COLORREF Ink() const {
      if (IsGrid()) return GridTheme().ink;
      return dark ? RGB(235, 238, 242) : GetSysColor(COLOR_WINDOWTEXT);
    }
    COLORREF Muted() const { return HighContrast() ? Ink() : dark ? RGB(192, 205, 224) : RGB(67, 85, 109); }
    COLORREF Panel() const {
      if (dark) return RGB(48, 61, 80);
      const auto theme = owner->snapshot ? owner->snapshot->theme : "";
      if (theme == "warm") return RGB(255, 252, 247);
      if (theme == "green") return RGB(246, 250, 246);
      return RGB(248, 250, 255);
    }
    COLORREF ButtonColor(bool selected) const {
      if (IsGrid()) return selected ? GridTheme().tint : GridTheme().paper;
      if (dark) return selected ? RGB(57, 69, 84) : RGB(43, 51, 62);
      return selected ? GetSysColor(COLOR_3DFACE) : Paper();
    }
    COLORREF StatusColor(Urgency value) const {
      if (HighContrast()) return Ink();
      if (dark) {
        if (value == Urgency::overdue) return RGB(255, 165, 158);
        if (value == Urgency::today) return RGB(255, 165, 158);
        if (value == Urgency::soon) return RGB(246, 213, 134);
        if (value == Urgency::week) return RGB(156, 196, 255);
        if (value == Urgency::later) return RGB(192, 205, 224);
      } else {
        if (value == Urgency::overdue) return RGB(159, 38, 34);
        if (value == Urgency::today) return RGB(159, 38, 34);
        if (value == Urgency::soon) return RGB(125, 83, 0);
        if (value == Urgency::week) {
          const auto theme = owner->snapshot ? owner->snapshot->theme : "";
          return theme == "warm" ? RGB(145, 76, 30) :
                 theme == "green" ? RGB(35, 104, 71) : RGB(49, 95, 173);
        }
        if (value == Urgency::later) return RGB(67, 85, 109);
      }
      return Ink();
    }
    void Label(HDC dc, RECT bounds, const std::wstring& label,
               COLORREF color, HFONT face) const {
      const auto previous = SelectObject(dc, face);
      SetBkMode(dc, TRANSPARENT);
      SetTextColor(dc, color);
      DrawTextW(dc, label.c_str(), -1, &bounds,
                DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS | DT_NOPREFIX);
      SelectObject(dc, previous);
    }
    void PaintButton(const DRAWITEMSTRUCT& draw) const {
      if (draw.CtlID >= kFirstGridCell) {
        PaintGridCell(draw);
        return;
      }
      RECT rect = draw.rcItem;
      const auto row_index = static_cast<int>(draw.CtlID) - static_cast<int>(kFirstRow);
      const bool is_row = row_index >= 0 && row_index < kRows;
      const bool selected = (draw.itemState & ODS_SELECTED) != 0;
      const auto surface = !is_row || selected || HighContrast() ? ButtonColor(selected) :
          dark ? RGB(43, 51, 62) : RGB(255, 255, 255);
      const auto brush = CreateSolidBrush(IsFocus() && is_row && !HighContrast() ? Paper() : surface);
      FillRect(draw.hDC, &rect, brush);
      DeleteObject(brush);
      if (IsFocus() && is_row && !HighContrast()) {
        const auto card = CreateSolidBrush(selected ? ButtonColor(true) : Panel());
        const auto old_brush = SelectObject(draw.hDC, card);
        const auto old_pen = SelectObject(draw.hDC, GetStockObject(NULL_PEN));
        RoundRect(draw.hDC, rect.left, rect.top, rect.right, rect.bottom - Scale(2), Scale(16), Scale(16));
        SelectObject(draw.hDC, old_pen);
        SelectObject(draw.hDC, old_brush);
        DeleteObject(card);
      }
      wchar_t label[256]{};
      GetWindowTextW(draw.hwndItem, label, static_cast<int>(std::size(label)));
      rect.left += Scale(IsFocus() && is_row ? 10 : 5);
      rect.right -= Scale(3);
      if (is_row && IsFocus()) {
        const auto tint = (!IsDateFocus() && row_index == 0) ? StatusColor(Urgency::week) : StatusColor(urgency[row_index]);
        if (row_index == 0) {
          RECT focal = rect;
          const int number_width = std::min<int>(Scale(98), (rect.right - rect.left) * 42 / 100);
          focal.right = focal.left + number_width;
          focal.bottom = rect.bottom - Scale(19);
          Label(draw.hDC, focal, hero_number, tint, kind == "agenda" ? clock_font : hero_number.size() > 3 ? title_font : hero_font);
          RECT unit = focal;
          unit.top = focal.bottom;
          unit.bottom = rect.bottom;
          Label(draw.hDC, unit, IsDateFocus() ? L"天 · " + hero_status : hero_status, tint, font);
          RECT title = rect;
          title.left = focal.right + Scale(4);
          title.bottom = rect.top + (rect.bottom - rect.top) / 2;
          Label(draw.hDC, title, titles[row_index], Ink(), title_font);
          RECT date = title;
          date.top = title.bottom;
          date.bottom = rect.bottom;
          Label(draw.hDC, date, dates[row_index], Muted(), font);
        } else {
          RECT status = rect;
          status.left = std::max(rect.left, rect.right - Scale(96));
          Label(draw.hDC, status, prefixes[row_index], tint, font);
          RECT title = rect;
          title.right = status.left;
          title.bottom = rect.top + (rect.bottom - rect.top) / 2;
          Label(draw.hDC, title, titles[row_index], Ink(), title_font);
          RECT date = title;
          date.top = title.bottom;
          date.bottom = rect.bottom;
          Label(draw.hDC, date, dates[row_index], Muted(), font);
        }
      } else if (is_row) {
        const auto previous = SelectObject(draw.hDC, font);
        SIZE prefix_size{};
        GetTextExtentPoint32W(draw.hDC, prefixes[row_index].c_str(),
                              static_cast<int>(prefixes[row_index].size()), &prefix_size);
        SelectObject(draw.hDC, previous);
        RECT status = rect;
        status.right = std::min(status.right, status.left + prefix_size.cx);
        Label(draw.hDC, status, prefixes[row_index], StatusColor(urgency[row_index]), font);
        rect.left = status.right;
        Label(draw.hDC, rect, titles[row_index], Ink(), slots <= 2 ? title_font : font);
      } else {
        Label(draw.hDC, rect, label, Ink(), draw.CtlID == kReveal ? title_font : font);
      }
      if (draw.itemState & ODS_FOCUS) DrawFocusRect(draw.hDC, &draw.rcItem);
    }

    void PaintHost(HDC dc) const {
      RECT rect{};
      GetClientRect(window, &rect);
      const auto brush = CreateSolidBrush(Paper());
      FillRect(dc, &rect, brush);
      DeleteObject(brush);
      const auto outline = CreateSolidBrush(dark ? RGB(79, 88, 102) : GetSysColor(COLOR_3DSHADOW));
      FrameRect(dc, &rect, outline);
      DeleteObject(outline);
      if (IsGrid()) {
        PaintGrid(dc, rect);
        return;
      }
      if (week_strip && owner->snapshot) {
        const int cell_width = (rect.right - Scale(16)) / 7;
        for (int off = -1; off <= 5; ++off) {
          const auto day = rendered_day + off;
          const auto found = owner->snapshot->day_counts.find(day);
          const int left = Scale(8) + (off + 1) * cell_width;
          RECT cell{left, Scale(kHeader), left + cell_width - 1, Scale(kHeader + 32)};
          if (off == 0) {
            const auto bg = CreateSolidBrush(Panel());
            FillRect(dc, &cell, bg);
            DeleteObject(bg);
          }
          const auto label = off == 0 ? L"今天" : CivilDate(day);
          const std::wstring dots = found == owner->snapshot->day_counts.end() ? L"—" :
              found->second == 0 ? L"" : found->second == 1 ? L"●" :
              found->second == 2 ? L"●●" : L"●●+";
          Label(dc, {left + Scale(2), cell.top, cell.right, cell.top + Scale(17)},
                label, off == 0 ? StatusColor(Urgency::week) : Ink(), font);
          Label(dc, {left + Scale(2), cell.top + Scale(17), cell.right, cell.bottom},
                dots, Muted(), font);
        }
      }
      const auto empty_top = Scale(kHeader + (week_strip ? 35 : 0));
      Label(dc, {Scale(12), empty_top, rect.right - Scale(8),
                 empty_top + Scale(kRow)}, empty, Ink(), font);
      if (progress >= 0) {
        RECT track{Scale(12), rect.bottom - Scale(25), rect.right - Scale(12), rect.bottom - Scale(22)};
        const auto bg = CreateSolidBrush(Panel());
        FillRect(dc, &track, bg); DeleteObject(bg);
        track.right = track.left + (track.right - track.left) * progress / 100;
        const auto fg = CreateSolidBrush(StatusColor(Urgency::week));
        FillRect(dc, &track, fg); DeleteObject(fg);
      }
      Label(dc, {Scale(12), rect.bottom - Scale(23), rect.right - Scale(8),
                 rect.bottom - Scale(2)}, footer, Ink(), font);
    }

    void ToggleTop() {
      top = !top;
      SetWindowPos(window, top ? HWND_TOPMOST : HWND_NOTOPMOST, 0, 0, 0, 0,
                   SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
      Save(true);
      Refresh();
    }

    static void CancelButton(HWND button) {
      if (!button) return;
      const bool captured = GetCapture() == button;
      SendMessageW(button, WM_CANCELMODE, 0, 0);
      SendMessageW(button, BM_SETSTATE, FALSE, 0);
      if (captured && GetCapture() == button) ReleaseCapture();
    }

    void CancelClicks() {
      CancelButton(header);
      for (const auto button : row_buttons) CancelButton(button);
      for (const auto button : grid.buttons) CancelButton(button);
    }

    void Save(bool open) const {
      if (owner->preferences.empty() || !window) return;
      RECT bounds{};
      GetWindowRect(window, &bounds);
      const auto dpi = DpiFor(window);
      const auto write = [&](const wchar_t* key, int value) {
        const auto text = std::to_wstring(value);
        WritePrivateProfileStringW(Section(), key, text.c_str(), owner->preferences.c_str());
      };
      write(L"x", bounds.left);
      write(L"y", bounds.top);
      write(L"w", MulDiv(bounds.right - bounds.left, 96, dpi));
      write(L"h", MulDiv(bounds.bottom - bounds.top, 96, dpi));
      write(L"top", top ? 1 : 0);
      write(L"open", open ? 1 : 0);
    }

    LRESULT Message(UINT message, WPARAM wparam, LPARAM lparam) {
      switch (message) {
        case WM_CREATE: CreateChildren(); return 0;
        case WM_SIZE: Layout(); return 0;
        case WM_GETMINMAXINFO: {
          auto* info = reinterpret_cast<MINMAXINFO*>(lparam);
          info->ptMinTrackSize = {Scale(kMinWidth), Scale(IsFocus() ? kFocusMinHeight : kMinHeight)};
          return 0;
        }
        case WM_NCCALCSIZE: return 0;
        case WM_NCHITTEST: {
          RECT rect{};
          GetWindowRect(window, &rect);
          const int x = GET_X_LPARAM(lparam), y = GET_Y_LPARAM(lparam);
          const int edge = Scale(6);
          const bool left = x < rect.left + edge, right = x >= rect.right - edge;
          if (y < rect.top + edge) return left ? HTTOPLEFT : right ? HTTOPRIGHT : HTTOP;
          if (y >= rect.bottom - edge)
            return left ? HTBOTTOMLEFT : right ? HTBOTTOMRIGHT : HTBOTTOM;
          if (left || right) return left ? HTLEFT : HTRIGHT;
          POINT point{x, y};
          ScreenToClient(window, &point);
          if (IsGrid() && point.y >= grid.date_top &&
              point.x >= Scale(12) && point.x < grid.track.right) return HTCLIENT;
          if (ChildWindowFromPointEx(window, point, CWP_SKIPINVISIBLE) == window) return HTCAPTION;
          return HTCLIENT;
        }
        case WM_DPICHANGED:
        case WM_DISPLAYCHANGE: {
          RECT bounds{};
          if (message == WM_DPICHANGED) bounds = *reinterpret_cast<RECT*>(lparam);
          else GetWindowRect(window, &bounds);
          const auto fitted = Fit(bounds);
          SetWindowPos(window, nullptr, fitted.left, fitted.top, fitted.right - fitted.left,
                       fitted.bottom - fitted.top, SWP_NOZORDER | SWP_NOACTIVATE);
          LoadFont();
          Layout();
          return 0;
        }
        case WM_EXITSIZEMOVE: Save(true); return 0;
        case WM_MOUSEWHEEL:
          if (IsGrid() && !grid.focus && grid.projection.stop > grid.projection.start) {
            const auto& p = grid.projection;
            const int delta = GET_WHEEL_DELTA_WPARAM(wparam);
            if (delta) {
              const int step = delta / WHEEL_DELTA;
              grid.start_hour = std::clamp(p.start / 60 - (step ? step : (delta > 0 ? 1 : -1)),
                                           0, 24 - (p.stop - p.start) / 60);
              Refresh();
            }
            return 0;
          }
          break;
        case WM_TIMER:
        case WM_TIMECHANGE:
        case WM_SETTINGCHANGE:
        case WM_SYSCOLORCHANGE: Refresh(); return 0;
        case WM_CONTEXTMENU: {
          const auto menu = CreatePopupMenu();
          AppendMenuW(menu, MF_STRING, kReveal, L"打开步调");
          AppendMenuW(menu, MF_STRING | (top ? MF_CHECKED : MF_UNCHECKED), kTop, L"置顶");
          AppendMenuW(menu, MF_STRING, kClose, L"关闭小组件");
          AppendMenuW(menu, MF_STRING, kExit, L"退出步调");
          POINT cursor{};
          GetCursorPos(&cursor);
          TrackPopupMenu(menu, TPM_RIGHTBUTTON, cursor.x, cursor.y, 0, window, nullptr);
          DestroyMenu(menu);
          return 0;
        }
        case WM_COMMAND: {
          const UINT id = LOWORD(wparam);
          if (id == kReveal) owner->Open(*this, std::nullopt);
          if (id == kTop) ToggleTop();
          if (id == kClose) SendMessageW(window, WM_CLOSE, 0, 0);
          if (id == kExit) owner->RequestExit();
          if (IsGrid() && id >= kFirstGridCell && HIWORD(wparam) == BN_CLICKED) {
            const auto i = id - kFirstGridCell;
            if (i < grid.cells.size() && reinterpret_cast<HWND>(lparam) == grid.buttons[i])
              owner->Open(*this, grid.cells[i].id);
          }
          if (id >= kFirstRow && id < kFirstRow + kRows) {
            if (const auto record = links[id - kFirstRow]) owner->Open(*this, record);
          }
          return 0;
        }
        case WM_DRAWITEM:
          PaintButton(*reinterpret_cast<DRAWITEMSTRUCT*>(lparam));
          return TRUE;
        case WM_ERASEBKGND: return 1;
        case WM_PAINT: {
          PAINTSTRUCT paint{};
          const HDC dc = BeginPaint(window, &paint);
          PaintHost(dc);
          EndPaint(window, &paint);
          return 0;
        }
        case WM_PRINTCLIENT:
          PaintHost(reinterpret_cast<HDC>(wparam));
          return 0;
        case WM_CLOSE:
          Save(false);
          DestroyWindow(window);
          owner->SignalPresence();
          if (!owner->HasWindows()) owner->Reveal();
          return 0;
        case WM_DESTROY:
          KillTimer(window, kRefresh);
          if (font) DeleteObject(font);
          if (title_font) DeleteObject(title_font);
          if (hero_font) DeleteObject(hero_font);
          if (clock_font) DeleteObject(clock_font);
          if (grid_small_font) DeleteObject(grid_small_font);
          font = title_font = hero_font = clock_font = grid_small_font = nullptr;
          grid = {};
          return 0;
        case WM_NCDESTROY: {
          const auto destroyed = window;
          window = nullptr;
          SetWindowLongPtrW(destroyed, GWLP_USERDATA, 0);
          return DefWindowProcW(destroyed, message, wparam, lparam);
        }
      }
      return DefWindowProcW(window, message, wparam, lparam);
    }

    static LRESULT CALLBACK WindowProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
      auto* note = reinterpret_cast<Note*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
      if (msg == WM_NCCREATE) {
        note = static_cast<Note*>(reinterpret_cast<CREATESTRUCTW*>(lp)->lpCreateParams);
        note->window = hwnd;
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(note));
      }
      return note ? note->Message(msg, wp, lp) : DefWindowProcW(hwnd, msg, wp, lp);
    }
  };

  State(HWND main, flutter::BinaryMessenger* messenger)
      : main(main), channel(messenger, "pace/desktop_widgets",
                            &flutter::StandardMethodCodec::GetInstance()) {
    WNDCLASSW type{};
    type.hInstance = GetModuleHandleW(nullptr);
    type.lpfnWndProc = Note::WindowProc;
    type.lpszClassName = kClass;
    type.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    RegisterClassW(&type);
    for (const auto* kind : {"agenda", "agenda-grid", "tasks", "deadlines", "countdowns"}) {
      for (int index = 0; index < 16; ++index) notes.emplace_back(this, kind, index);
    }
    channel.SetMethodCallHandler([this](const auto& call, auto result) {
      const auto& method = call.method_name();
      const auto* args = call.arguments();
      if (method == "publish") {
        const auto* map = args ? std::get_if<Map>(args) : nullptr;
        auto next = map ? Decode(*map) : std::nullopt;
        if (snapshot && (!next || snapshot->scope != next->scope)) {
          for (auto& note : notes) if (note.window) note.CancelClicks();
          taps.clear();
        }
        snapshot = std::move(next);
        Refresh();
        result->Success(Value(snapshot.has_value()));
      } else if (method == "clear") {
        for (auto& note : notes) if (note.window) note.CancelClicks();
        taps.clear();
        snapshot.reset();
        Refresh();
        result->Success(Value(true));
      } else if (method == "configure") {
        const auto* path = args ? std::get_if<std::string>(args) : nullptr;
        if (path && preferences.empty()) {
          preferences = Wide(*path);
          for (auto& note : notes)
            if (ReadSetting(note, L"open", 0)) Create(note, false);
        }
        result->Success(Value(!preferences.empty()));
      } else if (method == "add") {
        const auto* kind = args ? std::get_if<std::string>(args) : nullptr;
        const auto free = std::find_if(notes.begin(), notes.end(), [&](const Note& note) {
          return kind && note.kind == *kind && !note.window;
        });
        result->Success(Value(free != notes.end() && Create(*free, true)));
      } else if (method == "takeOpen") {
        if (taps.empty()) {
          result->Success();
        } else {
          result->Success(Value(taps.front()));
          taps.pop_front();
        }
      } else if (method == "exit") {
        result->Success(Value(true));
        RequestExit();
      } else {
        result->NotImplemented();
      }
    });
  }

  ~State() {
    channel.SetMethodCallHandler(nullptr);
    for (auto& note : notes) {
      if (note.window) {
        note.Save(true);
        DestroyWindow(note.window);
      }
    }
  }

  bool HasWindows() const {
    return std::any_of(notes.begin(), notes.end(), [](const Note& note) { return note.window; });
  }

  bool HandleMessage(MSG& message) const {
    if (!message.hwnd || message.message < WM_KEYFIRST || message.message > WM_KEYLAST) return false;
    const auto root = GetAncestor(message.hwnd, GA_ROOT);
    for (const auto& note : notes) {
      if (note.window && root == note.window) return IsDialogMessageW(root, &message) != FALSE;
    }
    return false;
  }

  void SignalPresence() {
    channel.InvokeMethod("windowsActive", std::make_unique<Value>(HasWindows()));
  }

  void Refresh() {
    for (auto& note : notes)
      if (note.window) note.Refresh();
  }

  void Reveal() {
    ShowWindow(main, IsIconic(main) ? SW_RESTORE : SW_SHOW);
    SetForegroundWindow(main);
  }

  void Hide() {
    // Mini windows continue using the same cloud session while the main window is hidden.
    SignalPresence();
    ShowWindow(main, SW_HIDE);
  }

  void RequestExit() { PostMessageW(main, WM_APP + 29, 0, 0); }

  void Open(const Note& note, std::optional<int64_t> id) {
    Reveal();
    if (!snapshot) return;
    Map link{{Value(std::string("scope")), Value(snapshot->scope)}, {Value(std::string("kind")), Value(std::string(note.Kind()))}};
    if (id) link.emplace(Value(std::string("id")), Value(*id));
    if (taps.size() == 8) taps.pop_front();
    taps.push_back(std::move(link));
    channel.InvokeMethod("openReady", nullptr);
  }

  int ReadSetting(const Note& note, LPCWSTR key, int fallback) const {
    if (preferences.empty()) return fallback;
    return static_cast<int>(GetPrivateProfileIntW(note.Section(), key, fallback, preferences.c_str()));
  }

  bool Create(Note& note, bool activate) {
    if (note.window) {
      ShowWindow(note.window, activate ? SW_SHOW : SW_SHOWNOACTIVATE);
      if (activate) SetForegroundWindow(note.window);
      return true;
    }
    RECT main_bounds{};
    GetWindowRect(main, &main_bounds);
    const auto dpi = DpiFor(main);
    const int w = std::clamp(ReadSetting(note, L"w", note.IsGrid() ? 790 : 300), kMinWidth, 2400);
    const int h = std::clamp(ReadSetting(note, L"h", note.IsGrid() ? 450 : 250),
                             note.IsFocus() ? kFocusMinHeight : kMinHeight, 1800);
    const int stagger = MulDiv((note.index % 6) * 28 + (note.kind == "agenda" ? 0 : 42), dpi, 96);
    const int x = ReadSetting(note, L"x", main_bounds.right - MulDiv(w + 20, dpi, 96) - stagger);
    const int y = ReadSetting(note, L"y", main_bounds.top + MulDiv(68, dpi, 96) + stagger);
    const auto monitor = MonitorFromPoint({x, y}, MONITOR_DEFAULTTONEAREST);
    const UINT screen_dpi = std::max(96u, FlutterDesktopGetDpiForMonitor(monitor));
    const auto bounds = Fit({x, y, x + MulDiv(w, screen_dpi, 96),
                            y + MulDiv(h, screen_dpi, 96)});
    note.top = ReadSetting(note, L"top", 0) != 0;
    const HWND window = CreateWindowExW(WS_EX_TOOLWINDOW | (note.top ? WS_EX_TOPMOST : 0),
        kClass, note.Title(), WS_POPUP | WS_THICKFRAME | WS_CLIPCHILDREN, bounds.left,
        bounds.top, bounds.right - bounds.left, bounds.bottom - bounds.top, nullptr, nullptr,
        GetModuleHandleW(nullptr), &note);
    if (!window) return false;
    note.Layout();
    ShowWindow(window, activate ? SW_SHOW : SW_SHOWNOACTIVATE);
    note.Save(true);
    SignalPresence();
    return true;
  }

  HWND main;
  flutter::MethodChannel<Value> channel;
  std::optional<Snapshot> snapshot;
  std::deque<Map> taps;
  std::wstring preferences;
  std::deque<Note> notes;
};

DesktopWidgets::DesktopWidgets(HWND main, flutter::BinaryMessenger* messenger)
    : state_(std::make_unique<State>(main, messenger)) {}
DesktopWidgets::~DesktopWidgets() = default;

bool DesktopWidgets::HasWindows() const { return state_->HasWindows(); }
bool DesktopWidgets::HandleMessage(MSG& message) const { return state_->HandleMessage(message); }
void DesktopWidgets::CloseMain() { state_->Hide(); }
