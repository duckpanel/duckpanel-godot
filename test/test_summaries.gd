extends RefCounted

const Summaries = preload("res://addons/duckpanel/summaries.gd")

var t


func test_ladders() -> void:
	t.assert_eq(Summaries.FRAMES, [4, 8, 12, 17, 25, 33, 50, 75, 100, 150, 250, 400, 700, 1000, 2000], "frames")
	t.assert_eq(Summaries.CALLS, [10, 25, 50, 100, 150, 250, 400, 600, 1000, 1500, 2500, 4000, 6000, 10000, 30000], "calls")
	t.assert_eq(Summaries.bucket(16.5, Summaries.FRAMES), 3, "17 ms")
	t.assert_eq(Summaries.bucket(17.4, Summaries.FRAMES), 3, "round before comparing")
