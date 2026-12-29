#ifndef RUNNER_AGENDA_GRID_H_
#define RUNNER_AGENDA_GRID_H_

#include <algorithm>
#include <cstdint>
#include <cstdlib>
#include <map>
#include <optional>
#include <set>
#include <tuple>
#include <vector>

namespace agenda_grid {

constexpr int kDayMinutes = 24 * 60;

struct Event {
  int64_t id;
  int64_t start;
  int64_t end;
  bool all_day;
};

struct Block {
  int64_t id;
  int column;
  int columns;  // An all-day or overnight event can span multiple dates.
  int start;
  int end;
  int lane = 0;
  int lanes = 1;
  bool overnight = false;
};

struct Projection {
  int64_t first_day;
  int days;
  int start;
  int stop;
  std::vector<bool> covered;
  std::vector<Block> banner;
  std::vector<Block> timed;
  std::optional<int64_t> focus;
  int64_t omitted = 0;
  bool at_least = false;
};

inline int64_t DayOf(int64_t minute) {
  return minute / kDayMinutes - (minute % kDayMinutes < 0 ? 1 : 0);
}

inline int PreferredStart(const std::vector<Block>& timed, int hours) {
  // Choose the range that intersects the most events, then the most minutes.
  // Prefer a familiar morning start when the data is sparse.
  std::tuple<size_t, int, int> best{};
  int selected = std::min(9, 24 - hours);
  for (int hour = 0; hour <= 24 - hours; ++hour) {
    size_t count = 0;
    int minutes = 0;
    for (const auto& event : timed) {
      const int visible = std::min((hour + hours) * 60, event.end) -
                          std::max(hour * 60, event.start);
      if (visible > 0) {
        ++count;
        minutes += visible;
      }
    }
    const auto score = std::make_tuple(count, minutes, 24 - std::abs(hour - 9));
    if (score > best) {
      best = score;
      selected = hour;
    }
  }
  return selected;
}

inline Projection Project(std::vector<Event> events, int64_t today,
                          int now, int days, int hours, int banner_lanes,
                          int max_lanes, bool focus_only,
                          int64_t covered_from, int64_t covered_through,
                          const std::map<int64_t, int64_t>& day_counts,
                          std::optional<int> start_hour = std::nullopt) {
  const auto first_day = today - (days == 7 ? 1 : 0);
  Projection result{first_day, days, 0, 0, {}, {}, {}, std::nullopt, 0, false};
  std::vector<int64_t> provided(days);
  std::set<int64_t> candidates, displayed;
  std::vector<Block> banners, timed;
  std::optional<std::tuple<int, int64_t, int64_t>> focus_priority;
  for (int col = 0; col < days; ++col) {
    const auto date = first_day + col;
    result.covered.push_back(date >= covered_from && date <= covered_through);
  }
  std::sort(events.begin(), events.end(), [](const Event& a, const Event& b) {
    return std::tie(a.start, a.end, a.id) < std::tie(b.start, b.end, b.id);
  });

  for (const auto& event : events) {
    if (event.end <= event.start) continue;
    const auto start_day = DayOf(event.start);
    const auto end_day = DayOf(event.end - 1);
    const auto from = std::max({start_day, first_day, covered_from});
    const auto through = std::min({end_day, first_day + days - 1, covered_through});
    if (from > through) continue;
    candidates.insert(event.id);
    const auto column = static_cast<int>(from - first_day);
    const auto span = static_cast<int>(through - from + 1);
    for (int col = column; col < column + span; ++col) ++provided[col];

    if (focus_only) {
      const auto now_absolute = today * kDayMinutes + now;
      const bool ended = event.end <= now_absolute;
      const auto priority = std::make_tuple(
          ended ? 3 : event.all_day ? 2 : event.start <= now_absolute ? 0 : 1,
          ended ? -event.end : event.start, event.id);
      if (!focus_priority || priority < *focus_priority) {
        focus_priority = priority;
        result.focus = event.id;
      }
    } else if (event.all_day || start_day != end_day) {
      banners.push_back({event.id, column, span, 0, 0, 0, 1,
                         start_day != end_day && !event.all_day});
    } else {
      timed.push_back({event.id, column, 1,
                       static_cast<int>(event.start - from * kDayMinutes),
                       static_cast<int>(event.end - from * kDayMinutes)});
    }
  }

  if (result.focus) displayed.insert(*result.focus);
  std::sort(banners.begin(), banners.end(), [](const Block& a, const Block& b) {
    return std::make_tuple(a.column, -a.columns, a.id) <
           std::make_tuple(b.column, -b.columns, b.id);
  });
  std::vector<int> occupied_until(banner_lanes);
  for (auto block : banners) {
    const auto lane = std::find_if(occupied_until.begin(), occupied_until.end(),
                                   [&](int end) { return end <= block.column; });
    if (lane == occupied_until.end()) continue;
    *lane = block.column + block.columns;
    block.lane = static_cast<int>(lane - occupied_until.begin());
    result.banner.push_back(block);
    displayed.insert(block.id);
  }

  hours = std::clamp(hours, 1, 24);
  result.start = std::clamp(start_hour.value_or(PreferredStart(timed, hours)), 0,
                            24 - hours) * 60;
  result.stop = result.start + hours * 60;
  for (int col = 0; col < days; ++col) {
    std::vector<int> lane_ends(max_lanes, result.start);
    auto group = result.timed.size();
    int group_end = result.start;
    int lane_count = 0;
    for (auto block : timed) {
      if (block.column != col || block.end <= result.start || block.start >= result.stop)
        continue;
      block.start = std::max(block.start, result.start);
      block.end = std::min(block.end, result.stop);
      if (block.start >= group_end) {
        for (auto index = group; index < result.timed.size(); ++index)
          result.timed[index].lanes = lane_count;
        group = result.timed.size();
        lane_count = 0;
      }
      const auto lane = std::find_if(lane_ends.begin(), lane_ends.end(),
                                     [&](int end) { return end <= block.start; });
      if (lane == lane_ends.end()) continue;
      *lane = block.end;
      block.lane = static_cast<int>(lane - lane_ends.begin());
      lane_count = std::max(lane_count, block.lane + 1);
      group_end = std::max(group_end, block.end);
      result.timed.push_back(block);
      displayed.insert(block.id);
    }
    for (auto index = group; index < result.timed.size(); ++index)
      result.timed[index].lanes = lane_count;
  }

  int64_t missing = 0;
  int unknown_days = 0;
  for (int col = 0; col < days; ++col) {
    if (!result.covered[col]) continue;
    const auto count = day_counts.find(first_day + col);
    if (count != day_counts.end() && count->second > provided[col]) {
      ++unknown_days;
      missing = std::max(missing, count->second - provided[col]);
    }
  }
  // An unknown multi-day record may contribute to more than one date's count.
  result.omitted = static_cast<int64_t>(candidates.size() - displayed.size()) +
                   missing;
  result.at_least = unknown_days > 1;
  return result;
}

}  // namespace agenda_grid

#endif  // RUNNER_AGENDA_GRID_H_
