extends SceneTree

const MEMORY_SCRIPT := preload("res://scripts/ai/commander_memory.gd")

## Menjadwalkan verifikasi setelah SceneTree siap agar FileAccess dapat diuji headless.
func _initialize() -> void:
	call_deferred("_run_tests")

## Menguji FIFO, clear, dan fallback file memory untuk menjaga kontrak penyimpanan Commander Tahap 5.
func _run_tests() -> void:
	var failures := 0
	MEMORY_SCRIPT.clear_memory()

	for index in range(1, 8):
		MEMORY_SCRIPT.append_entry("lesson %d" % index)

	var entries: Array[String] = MEMORY_SCRIPT.read_entries()
	if entries.size() == 5 and entries[0] == "lesson 3" and entries[4] == "lesson 7":
		print("PASS: FIFO retains the newest five entries")
	else:
		push_error("FAIL: FIFO result was %s" % [entries])
		failures += 1

	MEMORY_SCRIPT.clear_memory()
	if MEMORY_SCRIPT.read_entries().is_empty():
		print("PASS: clear_memory empties persisted entries")
	else:
		push_error("FAIL: clear_memory left entries behind")
		failures += 1

	DirAccess.remove_absolute(ProjectSettings.globalize_path(MEMORY_SCRIPT.MEMORY_PATH))
	if MEMORY_SCRIPT.read_entries().is_empty():
		print("PASS: missing memory file returns an empty array")
	else:
		push_error("FAIL: missing memory file did not return an empty array")
		failures += 1

	var corrupt_file := FileAccess.open(MEMORY_SCRIPT.MEMORY_PATH, FileAccess.WRITE)
	if corrupt_file == null:
		push_error("FAIL: could not create corrupt JSON test fixture")
		failures += 1
	else:
		corrupt_file.store_string("{broken json")
		corrupt_file.close()
		if MEMORY_SCRIPT.read_entries().is_empty():
			print("PASS: corrupt JSON returns an empty array")
		else:
			push_error("FAIL: corrupt JSON did not return an empty array")
			failures += 1

	MEMORY_SCRIPT.clear_memory()
	if failures == 0:
		print("CommanderMemory tests: all passed")
		quit(0)
	else:
		push_error("CommanderMemory tests: %d failed" % failures)
		quit(1)
