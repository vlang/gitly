module main

import time

fn test_activity_heatmap_starting_on_monday_has_no_padding() {
	// Dec 1, 2025 is a Monday.
	oldest := time.new(year: 2025, month: 12, day: 1)
	mut buckets := []int{len: 365}
	buckets[0] = 3
	buckets[10] = 8
	weeks := build_activity_heatmap(buckets, oldest)

	// 365 days = 52 full weeks plus today alone in the last column.
	assert weeks.len == 53
	assert weeks[0].days.len == 7
	assert weeks[52].days.len == 1
	assert weeks[0].days.all(!it.is_empty)
	assert weeks[0].month_label == 'Dec'
	// Jan 5, 2026 is the first Monday in January.
	assert weeks[5].month_label == 'Jan'
	assert weeks[4].month_label == ''
	// The last column never gets a label, so it cannot overflow the graph.
	assert weeks[52].month_label == ''

	assert weeks[0].days[0].count == 3
	assert weeks[0].days[0].level == 2
	assert weeks[0].days[0].label == 'Dec 1, 2025'
	assert weeks[1].days[3].count == 8
	assert weeks[1].days[3].level == 4
	assert weeks[0].days[1].level == 0
}

fn test_activity_heatmap_pads_first_week_and_skips_crowded_month_label() {
	// Nov 30, 2025 is a Sunday, so it is the only day in the first column.
	oldest := time.new(year: 2025, month: 11, day: 30)
	weeks := build_activity_heatmap([]int{len: 365}, oldest)

	assert weeks[0].days.len == 7
	assert weeks[0].days[..6].all(it.is_empty)
	assert !weeks[0].days[6].is_empty
	assert weeks[0].days[6].label == 'Nov 30, 2025'
	// "Nov" would overlap "Dec" in the very next column.
	assert weeks[0].month_label == ''
	assert weeks[1].month_label == 'Dec'
	mut real_days := 0
	for week in weeks {
		real_days += week.days.filter(!it.is_empty).len
	}
	assert real_days == 365
}

fn test_activity_heatmap_without_days_is_empty() {
	assert build_activity_heatmap([]int{}, time.now()).len == 0
}
