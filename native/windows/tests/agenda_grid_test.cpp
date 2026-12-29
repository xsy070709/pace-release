#include "../runner/agenda_grid.h"

#include <cassert>
#include <iostream>

using agenda_grid::Event;
using agenda_grid::Project;

int main() {
  constexpr int today = 2;
  constexpr int midnight = today * agenda_grid::kDayMinutes;
  constexpr int hour = 60;

  const auto seven_days = Project(
      {{1, midnight - 18 * hour, midnight - 15 * hour, false},
       {2, midnight + 8 * hour, midnight + 11 * hour, false},
       {3, midnight + 10 * hour, midnight + 13 * hour, false},
       {4, midnight + 15 * hour, midnight + 16 * hour, false},
       {5, midnight + 22 * hour, midnight + 23 * hour, false},
       {6, midnight - hour, midnight + 2 * hour, false},
       {7, midnight, midnight + 24 * hour, true},
       {8, midnight + 24 * hour, midnight + 25 * hour, false}},
      today, 10 * hour, 7, 8, 1, 3, false, today - 1, today + 5, {}, 9);
  assert(seven_days.first_day == today - 1 && seven_days.days == 7);
  assert(std::all_of(seven_days.covered.begin(), seven_days.covered.end(),
                     [](bool day) { return day; }));
  assert(seven_days.banner.size() == 1 && seven_days.banner.front().id == 6);
  assert(seven_days.banner.front().overnight && seven_days.banner.front().columns == 2);
  assert(seven_days.timed.size() == 3 && seven_days.timed[0].id == 2);
  assert(seven_days.timed[0].start == 9 * hour && seven_days.timed[0].end == 11 * hour);
  assert(seven_days.timed[0].lane == 0 && seven_days.timed[1].lane == 1);
  assert(seven_days.timed[0].lanes == 2 && seven_days.timed[1].lanes == 2);
  assert(seven_days.timed[2].lanes == 1);
  // The overnight event spans two dates; the four hidden records are distinct.
  assert(seven_days.omitted == 4 && !seven_days.at_least);
  std::cout << "seven dates, clipped duration, overlap, lane reuse, overnight and omissions PASS\n";

  const auto old_cache = Project(
      {{9, midnight - 24 * hour, midnight + 2 * hour, true}},
      today, 0, 7, 8, 2, 3, false, today, today + 3,
      {{today - 1, 8}, {today, 3}, {today + 1, 1}}, 0);
  assert(!old_cache.covered.front() && old_cache.covered[1] && !old_cache.covered.back());
  assert(old_cache.banner[0].column == 1 && old_cache.banner[0].columns == 1);
  assert(old_cache.omitted == 2 && old_cache.at_least);
  std::cout << "older cache coverage, clipped banner, conservative cache omissions PASS\n";

  const auto focus = Project(
      {{11, midnight + 7 * hour, midnight + 9 * hour, false},
       {12, midnight + 11 * hour, midnight + 12 * hour, false},
       {13, midnight, midnight + 24 * hour, true},
       {14, midnight + 10 * hour, midnight + 11 * hour, false}},
      today, 10 * hour + 30, 1, 6, 1, 1, true, today, today + 5, {});
  assert(focus.focus == 14 && focus.omitted == 3);
  assert(focus.timed.empty() && focus.banner.empty());
  std::cout << "one-day focus and hidden-count PASS\n";

  const auto overnight_from_midnight = Project(
      {{15, -1500, -1440, false}, {16, -1440, -1380, false}},
      0, 0, 7, 8, 1, 1, false, -1, 5, {}, 0);
  assert(overnight_from_midnight.timed.size() == 1);
  assert(overnight_from_midnight.timed.front().id == 16 && overnight_from_midnight.banner.empty());
  std::cout << "exclusive midnight and negative civil dates PASS\n";

  const auto evening = Project(
      {{17, midnight + 20 * hour, midnight + 21 * hour, false},
       {18, midnight + 22 * hour, midnight + 23 * hour, false},
       {19, midnight + 20 * hour, midnight + 22 * hour, false}},
      today, 0, 1, 5, 1, 1, false, today, today, {});
  assert(evening.start <= 20 * hour && evening.stop >= 23 * hour);
  assert(evening.timed.size() == 2 && evening.omitted == 1);
  std::cout << "auto-range for evening-only agenda and lane capacity PASS\n";
}
